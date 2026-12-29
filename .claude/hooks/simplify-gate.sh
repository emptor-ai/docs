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
  *'"UserPromptSubmit"'*)
    # A new prompt ends any turn whose Stop never ran (an API error, say), so drop its unpinned run.
    simplify_prompt_re='"prompt":"([[:space:]]|\\[nrt])*/simplify([[:space:]"]|\\[nrt])'
    if [[ ! $input =~ $simplify_prompt_re ]]; then
      [[ $input =~ \"session_id\":\"([A-Za-z0-9_-]+)\" ]] && rm -f "${TMPDIR:-/tmp}/claude-simplify-pending-${BASH_REMATCH[1]}"
      exit 0
    fi ;;
esac
if ! command -v jq >/dev/null 2>&1; then
  # Without a parser, block whenever the words `git` and `commit` both appear (not `commit-rules.md` and the like).
  b='[^[:alnum:]_/.-]' git_word="(^|$b|/)git($b|\$)" commit_word="(^|$b)commit($b|\$)"
  [[ $input == *'"PreToolUse"'* && $input =~ $git_word && $input =~ $commit_word ]] &&
    block "simplify-gate needs jq to check this commit; install it (e.g. \`brew install jq\`) and retry."
  exit 0
fi
eval "$(jq -r '@sh "event=\(.hook_event_name // "") session=\(.session_id // "default") cwd=\(.cwd // ".")
  cmd=\(.tool_input.command // "") skill=\(.tool_input.skill // "") prompt=\(.prompt // "")"' <<<"$input")"
pending="${TMPDIR:-/tmp}/claude-simplify-pending-$session"
cd "$cwd" 2>/dev/null

# Sets git_dir and top for the repo containing the current directory; fails outside a repo.
repo_info() { { read -r git_dir && read -r top; } < <(git rev-parse --absolute-git-dir --show-toplevel 2>/dev/null); }
# Sets key to what a commit could record, as "head worktree staged":
# - worktree: the working tree, tracked and untracked (so `commit -a` and new files count);
# - staged: for paths whose index entry differs from both HEAD and the working tree (staged, then changed again, or
#   `git rm --cached` of a file still on disk), a hash of those entries; else "-". Ordinary staging leaves the key
#   unchanged, and staging simplify's own fixes over an older staged version clears it;
# - head: so an approval is used up by the commit it allows (or by a reset/squash).
# Also sets head, head_tree, worktree and staged.
content_key() {
  local idx="$git_dir/simplify-index.$$" status index_tree diverged
  # -p keeps the mtime git uses to spot racily-clean entries (edited in the same second they were staged).
  cp -p "$git_dir/index" "$idx" 2>/dev/null
  worktree=$(export GIT_INDEX_FILE=$idx; git add -A :/ >/dev/null 2>&1 && git write-tree)
  status=$?
  rm -f "$idx"
  [ $status = 0 ] || return 1
  index_tree=$(git write-tree) || return 1
  if head=$(git rev-parse -q --verify HEAD); then head_tree=$(git rev-parse "HEAD^{tree}")
  else head=none head_tree=$(git hash-object -t tree /dev/null); fi
  staged=-
  if [ "$index_tree" != "$head_tree" ] && [ "$index_tree" != "$worktree" ]; then
    # Raw (-z) paths, so names git would quote still sort and compare correctly.
    diverged=$(LC_ALL=C comm -12 <(git diff-tree -r -z --name-only --no-renames "$head_tree" "$index_tree" | tr '\0' '\n') \
      <(git diff-tree -r -z --name-only --no-renames "$index_tree" "$worktree" | tr '\0' '\n'))
    [ -n "$diverged" ] && staged=$({ printf '%s\n' "$diverged"
      git ls-tree -r -z --full-tree "$index_tree" | tr '\0' '\n' | awk 'NR == FNR { d[$0]; next } substr($0, index($0, "\t") + 1) in d' <(printf '%s\n' "$diverged") -
    } | git hash-object --stdin)
  fi
  key="$head $worktree $staged"
}
approved_file() { echo "$git_dir/claude-simplify-approved"; }
record_pending() { repo_info && echo "$top" > "$pending"; exit 0; }

case $event in
  UserPromptSubmit) [[ $prompt =~ ^[[:space:]]*/simplify([[:space:]]|$) ]] && record_pending; exit 0 ;;
  PostToolUse) [ "$skill" = simplify ] && record_pending; exit 0 ;;
  Stop)
    [ -f "$pending" ] || exit 0
    read -r ran_in < "$pending"
    cd "$ran_in" 2>/dev/null && repo_info && content_key && echo "$key" > "$(approved_file)"
    rm -f "$pending"
    exit 0 ;;
  PreToolUse) ;;
  *) exit 0 ;;
esac

# Reduce the command to its shell structure: join continuation lines, drop here-document bodies, swap quoted
# strings for placeholders (restored for `cd "/repo"` and `git -C "/repo"`), and drop comments.
quote_re="(\"[^\"]*\"|'[^']*')"
continuation=$'\\\n'
masked=${cmd//"$continuation"/ }
if [[ $masked == *'<<'* ]]; then
  lines=$masked masked="" heredoc_end="" to_shell="" shell_bodies="" expanding="" expanded_bodies=""
  # Fail closed: a shell named anywhere on the opening line may be running the here-document.
  shell_word_re='(^|[[:space:];&|({/])(bash|sh|zsh|dash)([[:space:];&|)<]|$)'
  quoted_delim_re="<<-?[[:space:]]*[\\\\\"']"
  heredoc_re='(^|[^<])<<-?[[:space:]]*([^[:space:];&|<>()]+)'
  while IFS= read -r line; do
    if [ -n "$heredoc_end" ]; then
      # A here-document fed to a shell is a program, not text; it's checked for commits below.
      [ -n "$to_shell" ] && shell_bodies+="$line;"
      # An unquoted delimiter means the shell runs $(...) and `...` in the body, whoever reads it.
      [ -n "$expanding" ] && expanded_bodies+="$line;"
      [[ $line =~ ^[[:space:]]*"$heredoc_end"[[:space:]]*$ ]] && heredoc_end=""
      continue
    fi
    masked+="$line"$'\n'
    [[ $line == *'<<'* ]] || continue
    # Look for `<<` outside quoted strings and comments; a quoted delimiter (<<'EOF') keeps its text.
    probe=$line
    while [[ $probe =~ $quote_re ]]; do q=${BASH_REMATCH[1]}; probe=${probe/"$q"/${q//[\"\'<]/}}; done
    probe=" $probe"; probe=${probe%%[[:space:]]#*}
    [[ $probe =~ $heredoc_re ]] && heredoc_end=${BASH_REMATCH[2]//\\/} to_shell="" expanding=""
    if [ -n "$heredoc_end" ]; then
      shell_probe=$line
      while [[ $shell_probe =~ $quote_re ]]; do shell_probe=${shell_probe/"${BASH_REMATCH[1]}"/__q__}; done
      shell_probe=" $shell_probe"; shell_probe=${shell_probe%%[[:space:]]#*}
      [[ $shell_probe =~ $shell_word_re ]] && to_shell=1
      [[ $line =~ $quoted_delim_re ]] || expanding=1
    fi
  done <<<"$lines"
fi
quoted=()
# Prints $1 with quote placeholders restored as their unquoted text, in one left-to-right pass.
unquote() {
  local rest=$1 out="" q
  while [[ $rest =~ __q([0-9]+)__ ]]; do
    q=${quoted[${BASH_REMATCH[1]}]}
    out+=${rest%%"${BASH_REMATCH[0]}"*}${q:1:${#q}-2}
    rest=${rest#*"${BASH_REMATCH[0]}"}
  done
  echo "$out$rest"
}
while [[ $masked =~ $quote_re ]]; do
  quoted+=("${BASH_REMATCH[1]}")
  masked=${masked/"${BASH_REMATCH[1]}"/__q$((${#quoted[@]} - 1))__}
done
# A quoted plain word ("commit", "-C", "/usr/bin/git") is the same word to the shell, so put those back unquoted.
option_token_re="^[^[:space:];&|<>()#\$\`\"'\\\\]+\$"
for i in "${!quoted[@]}"; do
  q=${quoted[i]}; q=${q:1:${#q}-2}
  [[ $q =~ $option_token_re ]] && masked=${masked//"__q${i}__"/"$q"}
done
# A comment runs to the end of its line, so strip comments before joining lines.
[[ $masked == *'#'* ]] && masked=$(sed -E 's/(^|[[:space:];&|(])#.*/\1/' <<<"$masked")
masked=${masked//$'\n'/;}

# A command in command position: after a separator, a control keyword, env assignments or a wrapper (with options),
# here `git` (optionally path-qualified) with optional global options.
# Options, with values; a quoted token left masked (it has spaces or `$`) counts as an option.
opts_re='(([[:space:]]+(-[^[:space:];&|()]*|__q[0-9]+__)([[:space:]]+[^-[:space:];&|()][^[:space:];&|()]*)?)*)'
wrapper="([^[:space:];&|()]*/)?((env|command|builtin|exec|eval|time|sudo|nice|nohup)${opts_re}|timeout${opts_re}[[:space:]]+[0-9.][^[:space:];&|()]*)"
cmd_pos="(^|[;&|()\`{])[[:space:]]*(([A-Za-z_][A-Za-z0-9_]*=([^[:space:]\\\\]|\\\\.)*|${wrapper}|if|elif|then|else|while|until|do|!)[[:space:]]+)*"
git_bin='([^[:space:];&|()]*/)?git'
# git's global options: only these take a separate value, so `git -C x log --grep commit` isn't a commit.
git_global_opts='(([[:space:]]+((-[Cc]|--(git-dir|work-tree|namespace|config-env|exec-path|attr-source|shallow-file|super-prefix|list-cmds))[[:space:]]+([^[:space:];&|()\\]|\\.)+|-[^[:space:];&|()]*|__q[0-9]+__))*)'
commit_tail='[[:space:]]+commit([^[:alnum:]_-]|$)'
commit_re="${cmd_pos}${git_bin}${git_global_opts}${commit_tail}"
# Substitutions ($(...) / `...`) run even inside double quotes, in shell programs and in unquoted here-documents
# alike. Fail closed: any one whose text has `git` and then `commit` counts.
subst_commit=""
subst_word_re='(^|[^[:alnum:]_.-])git([^[:alnum:]_.-]([^;&|]|&[^&;|])*)?[^[:alnum:]_-]commit([^[:alnum:]_-]|$)'
# Escaped markers (\$( and \`) are literal text, e.g. Markdown code spans in a PR body, unless a shell then runs
# the result, so only drop them from bodies no shell reads.
bodies=$expanded_bodies
bodies=${bodies//'\\'/}; bodies=${bodies//'\$'/}; bodies=${bodies//'\`'/}
bodies=$shell_bodies$bodies
rest=$bodies
while [[ $rest == *'$('* ]]; do rest=${rest#*'$('}; [[ ${rest%%')'*} =~ $subst_word_re ]] && subst_commit=1; done
rest=$bodies
while [[ $rest == *'`'*'`'* ]]; do rest=${rest#*'`'}; [[ ${rest%%'`'*} =~ $subst_word_re ]] && subst_commit=1; rest=${rest#*'`'}; done
while [[ $shell_bodies =~ $quote_re ]]; do shell_bodies=${shell_bodies/"${BASH_REMATCH[1]}"/__q__}; done
[[ -n $subst_commit || ( -n $shell_bodies && $shell_bodies =~ $commit_re ) ]] &&
  block "Run \`git commit\` directly, not through a shell reading a here-document, so simplify-gate can check it."

# A commit inside a quoted program for a nested shell (`bash -c '... git commit ...'`) can't be checked here.
nested_re="${cmd_pos}(([^[:space:];&|()]*/)?(bash|sh|zsh|dash)${opts_re}[[:space:]]+-[[:alpha:]]*c[[:alpha:]]*|eval)([[:space:]]+--)?[[:space:]]+[$]?__q([0-9]+)__"
# A here-string program (`bash <<< "git commit ..."`) is the same thing.
herestring_re="${cmd_pos}([^[:space:];&|()]*/)?(bash|sh|zsh|dash)${opts_re}[[:space:]]*<<<[[:space:]]*[$]?__q([0-9]+)__"
# So is `env -S "git commit ..."`, which splits the string into a command.
env_split_re="${cmd_pos}([^[:space:];&|()]*/)?env([[:space:]]+-[^[:space:]]*)*[[:space:]]+(-[[:alnum:]]*S|--split-string=?)[[:space:]]*[$]?__q([0-9]+)__"
for re in "$nested_re" "$herestring_re" "$env_split_re"; do
  rest=$masked
  while [[ $rest =~ $re ]]; do
    rest=${rest#*"${BASH_REMATCH[0]}"}
    q=${quoted[${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}]}
    q=${q:1:${#q}-2}
    [[ ${q//$'\n'/;} =~ $commit_re ]] && block "Run \`git commit\` directly, not through a nested shell, so simplify-gate can check it."
  done
done
[[ $masked =~ $commit_re ]] || exit 0
match=${BASH_REMATCH[0]}
opts=""
git_opts_re="(^|[[:space:];&|(\`{/])git${git_global_opts}${commit_tail}\$"
[[ $match =~ $git_opts_re ]] && opts=${BASH_REMATCH[2]}
wrapper_part=${match%"${BASH_REMATCH[0]}"}
[[ ${masked#*"$match"} =~ $commit_re ]] && block "Run one \`git commit\` per Bash call, so simplify-gate can check each."
# Git settings that point the commit somewhere else (GIT_DIR, GIT_INDEX_FILE, --work-tree, core.worktree, ...).
redirect="simplify-gate can't check commits that redirect git (GIT_* variables other than author/committer/editor"
redirect+=" settings, --git-dir, --work-tree, core.worktree); commit from inside the repo."
[[ $(unquote "$opts") =~ --(git-dir|work-tree)|core\.worktree ]] && block "$redirect"
# `env -C dir` / `sudo -D dir` (or --chdir) runs the commit somewhere the hook doesn't resolve.
before=${masked%%"$match"*}
chdir_re='(^|[;&|(`{[:space:]/])(env|sudo)([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+(-[[:alnum:]]*[CD]|--chdir)'
# Only the wrapper part counts: git's own -C comes after `git` and is resolved below.
[[ $(unquote "$wrapper_part") =~ $chdir_re ]] && block "Use \`cd dir && git commit\` rather than \`env -C\` or \`sudo -D\`, so simplify-gate can resolve the repo."
env_re='(^|[[:space:];&|(])(GIT_[A-Z_]+)='
safe_env='^GIT_((AUTHOR|COMMITTER)_[A-Z]+|EDITOR|SEQUENCE_EDITOR|PAGER|TERMINAL_PROMPT|SSH_COMMAND)$'
rest=$masked
while [[ $rest =~ $env_re ]]; do
  rest=${rest#*"${BASH_REMATCH[0]}"}
  [[ ${BASH_REMATCH[2]} =~ $safe_env ]] || block "$redirect"
done

# The hook sees the repo before the command runs, so a step ahead of the commit that could change files
# (`printf x >> f && git commit -am x`) must run in its own Bash call. `cd`, plain `git add` and read-only commands
# are fine.
# Drop harmless redirections (2>&1, >/dev/null) first, so they don't hide a `cd` from the repo resolution below.
# A descriptor number only counts at the start of a word (`2>`); in `repo2>/dev/null` the 2 is part of the path.
harmless_redirects='s/(^|[[:space:]])[0-9]+>/\1>/g; s/>&([0-9]+-?|-)([[:space:];&|()<>]|$)/\2/g; s/&?>>?[[:space:]]*\/dev\/null//g'
[[ $before == *'>'* ]] && before=$(sed -E "$harmless_redirects" <<<"$before")
# The commit's own redirections run before git does, so `git commit -am x > tracked` would commit the truncation.
commit_cmd=${match: -1}${masked#*"$match"}  # keep the delimiter commit_tail consumed (`;` or `>`)
[[ $commit_cmd == *'>'* ]] && commit_cmd=$(sed -E "$harmless_redirects" <<<" $commit_cmd")
commit_cmd=${commit_cmd//'&>'/'>'}
[[ ${commit_cmd%%[;&|]*} == *'>'* ]] &&
  block "Redirect \`git commit\` output only to /dev/null or another descriptor, so simplify-gate sees what it commits."
steps=$before
for sep in '&&' '||' '|' '&'; do steps=${steps//"$sep"/;}; done
read_only="(cd|pushd|pwd|ls|cat|grep|wc|head|tail|echo|true|test|\\[|${git_bin}${git_global_opts}[[:space:]]+(status|diff|log|show|rev-parse|ls-files|branch|remote))([[:space:]][^>]*)?"
git_add="${git_bin}${git_global_opts}[[:space:]]+add([[:space:]]+(-[Auv]+|--all|--update|--verbose|--|[^-[:space:]>][^[:space:]>]*))*"
safe_step="^[[:space:]({]*(${read_only}|${git_add})?[[:space:])}]*\$"
output_re='git.*--output(=|__q|[[:space:]]|$)'
IFS=';' read -ra steps <<<"$steps"
for step in "${steps[@]}"; do
  # Double-quoted arguments still run substitutions, so look inside them too (single pass, never rescanning).
  rest=$step expanded=""
  while [[ $rest =~ __q([0-9]+)__ ]]; do
    q=${quoted[${BASH_REMATCH[1]}]}; [[ $q == \'* ]] && q=""
    expanded+=${rest%%"${BASH_REMATCH[0]}"*}$q
    rest=${rest#*"${BASH_REMATCH[0]}"}
  done
  expanded+=$rest; expanded=${expanded//'\\'/}; expanded=${expanded//'\$'/}; expanded=${expanded//'\`'/}
  [[ $step =~ $safe_step && ! $(unquote "$step") =~ $output_re && $expanded != *'$('* &&
    $expanded != *'`'* && $step != *'<('* ]] ||
    block "Run \`git commit\` in its own Bash call (leading \`cd\`, plain \`git add\` or read-only commands are fine), so simplify-gate sees what it commits: $step"
done

# Resolve the repo being committed to: the hook's cwd, then each `cd dir` before the commit, then `git -C dir`.
cd_arg() {
  local dir=$1 q rest name
  if [[ $dir =~ ^__q([0-9]+)__$ ]]; then
    q=${quoted[${BASH_REMATCH[1]}]}
    dir=${q:1:${#q}-2}
  fi
  # An unquoted ~ is $HOME (a quoted one is literal), and `\ ` is an escaped space.
  if [ -z "$q" ]; then
    dir=${dir/#\~/"$HOME"}
    rest=$dir dir=""
    while [[ $rest =~ \\(.) ]]; do dir+=${rest%%"${BASH_REMATCH[0]}"*}${BASH_REMATCH[1]}; rest=${rest#*"${BASH_REMATCH[0]}"}; done
    dir+=$rest
  fi
  # `cd -` returns to the directory before the last `cd` in this command; earlier ones can't be known here.
  if [ "$dir" = - ]; then
    [ -n "$prev_dir" ] || block "simplify-gate can't resolve \`cd -\`; use the directory path, then commit."
    dir=$prev_dir
  fi
  # Expand plain `$NAME`/`${NAME}` variables like $HOME (not single-quoted); an unset one can't be resolved.
  if [[ $q != \'* ]]; then
    rest=$dir dir=""
    while [[ $rest =~ \$\{?([A-Za-z_][A-Za-z0-9_]*)\}? ]]; do
      name=${BASH_REMATCH[1]}
      [ -n "${!name+set}" ] || block "simplify-gate could not resolve \$$name in $1; run \`git commit\` from inside the repo."
      dir+=${rest%%"${BASH_REMATCH[0]}"*}${!name}
      rest=${rest#*"${BASH_REMATCH[0]}"}
    done
    dir+=$rest
  fi
  prev=$PWD
  cd "$dir" 2>/dev/null || block "simplify-gate could not resolve the repo ($dir); run \`git commit\` from inside the repo."
  prev_dir=$prev
}
# Calls cd_arg on group $3 of each match of regex $2 in text $1, left to right.
cd_each() {
  local text=$1
  while [[ $text =~ $2 ]]; do text=${text#*"${BASH_REMATCH[0]}"}; cd_arg "${BASH_REMATCH[$3]:-~}"; done
}
# A bare `cd` goes to $HOME; a bare `pushd` swaps with the directory stack, which the hook can't see.
bare_pushd_re='(^|[;&|({])[[:space:]]*pushd[[:space:]]*([;&|)]|$)'
[[ $before =~ $bare_pushd_re ]] &&
  block "simplify-gate can't resolve a bare \`pushd\`; use \`cd dir\`, then commit."
# A `cd` inside a subshell doesn't outlive it, so `(cd a); git commit` would resolve the wrong repo.
subshell_cd_re='\(([^)]*[;&|{])?[[:space:]]*(cd|pushd)([[:space:]][^)]*)?\)'
[[ $before =~ $subshell_cd_re ]] && block "simplify-gate can't follow a \`cd\` inside a subshell; use a plain \`cd dir && git commit\`."
# After `||` a `cd` only runs if the previous step failed, which the hook can't know.
or_cd_re='\|\|[[:space:]({]*(cd|pushd)([[:space:]]|$)'
# A `cd` that is backgrounded (`cd x &`) or piped (`cd x | cat`) runs in a subshell.
async_cd_re='(^|[;&|({])[[:space:]]*(cd|pushd)([[:space:]][^;&|]*)?(&([^&]|$)|\|([^|]|$))'
# (the separator just before the commit belongs to the match, so add it back)
[[ $before${match:0:1} =~ $async_cd_re ]] && block "simplify-gate can't follow a backgrounded or piped \`cd\`; use \`cd dir && git commit\`."
[[ $before =~ $or_cd_re ]] && block "simplify-gate can't tell which \`cd\` in an \`||\` chain runs; use one \`cd dir && git commit\`."
prev_dir=""
cd_each "$before" "(^|[;&|({])[[:space:]]*(cd|pushd)(([[:space:]]+(-[LPe@]+|--))*[[:space:]]+(-|([^-[:space:];&|)\\\\]|\\\\.)([^[:space:];&|)\\\\]|\\\\.)*))?([[:space:];&|)]|\$)" 6
cd_each "$opts" '-C[[:space:]]+(([^[:space:]\\]|\\.)+)' 1

repo_info || exit 0
[ -f "$git_dir/MERGE_HEAD" ] && exit 0
content_key || block "simplify-gate could not read the working tree of $top; fix that, then commit again."
[ "$worktree" = "$head_tree" ] && [ "$staged" = - ] && exit 0
approved=$(approved_file)
read -r approved_key 2>/dev/null < "$approved"
[[ $approved_key == "$key" || ( $staged == - && $approved_key == "$head $worktree "* ) ]] && exit 0
read -r ran_in 2>/dev/null < "$pending"
if [ "$ran_in" = "$top" ]; then
  rm -f "$pending"
  echo "$key" > "$approved"
  exit 0
fi

block "Commit blocked: run the simplify skill on these changes first (Skill tool, skill: \"simplify\"),
stage the fixes you keep, then commit again."
