# `git stack`: stacked branches as one table.
#
#   use ~/nux/stack *
#   git stack                       the stack the current branch is in
#   git stack a b c                 these branches, in this order

# The repository's main branch: origin's HEAD, else main or master.
def main-branch []: nothing -> string {
  let origin = (^git symbolic-ref -q --short refs/remotes/origin/HEAD | complete | get stdout | str trim)
  if $origin != "" { return ($origin | str replace "origin/" "") }
  let local = (^git branch '--format=%(refname:short)' | lines)
  if "main" in $local { "main" } else { "master" }
}

def is-ancestor [a: string, b: string]: nothing -> bool {
  (^git merge-base --is-ancestor $a $b | complete | get exit_code) == 0
}

# The local branches that share the current branch's line: the ones below it
# and the ones on top of it, from main up.
def current-stack [main: string]: nothing -> list<string> {
  let head = (^git rev-parse HEAD | str trim)
  ^git branch '--format=%(refname:short)' --no-merged $main
  | lines
  | where $it != ""
  | where {|branch| (is-ancestor $branch $head) or (is-ancestor $head $branch) }
  | each {|branch|
      {branch: $branch, depth: (^git rev-list --count $"($main)..($branch)" | into int)}
    }
  | sort-by depth
  | get branch
}

# How the branch stands against its remote branch.
def remote-state [branch: string]: nothing -> string {
  let remote = $"origin/($branch)"
  if (^git rev-parse -q --verify $remote | complete | get exit_code) != 0 {
    return "not pushed"
  }
  let counts = (^git rev-list --left-right --count $"($branch)...($remote)" | str trim | split row "\t" | into int)
  match $counts {
    [0, 0] => "in sync"
    [$ahead, 0] => $"($ahead) to push"
    [0, $behind] => $"($behind) behind"
    [$ahead, $behind] => $"diverged: ($ahead) to push, ($behind) on remote"
  }
}

# Each branch of a stack against the branch below it: branch, base, commits,
# files, added, deleted, remote (in sync, to push, behind, diverged, not
# pushed), and pr: number and state, where `gh` is logged in.
#
# Without names, the stack the current branch is in: the local branches not
# yet merged into main that are below or on top of it. With names, those, in
# the order given, each on the one before (the first on main).
export def "git stack" [...branches: string]: nothing -> table {
  let main = (main-branch)
  let branches = if ($branches | is-empty) { current-stack $main } else { $branches }
  let prs = try {
    ^gh pr list --state all --limit 200 --json number,headRefName,state,isDraft o+e>| complete
    | if $in.exit_code == 0 { $in.stdout | from json } else { [] }
  } catch { [] }
  $branches
  | enumerate
  | each {|entry|
      let branch = $entry.item
      let base = if $entry.index == 0 { $main } else { $branches | get ($entry.index - 1) }
      let numstat = (
        ^git diff --numstat $"($base)...($branch)"
        | lines
        | where $it != ""
        | parse "{added}\t{deleted}\t{path}"
      )
      let pr = ($prs | where headRefName == $branch | get -o 0)
      {
        branch: $branch
        base: $base
        commits: (^git rev-list --count $"($base)..($branch)" | into int)
        files: ($numstat | length)
        # Binary files count as no lines (git gives "-").
        added: ($numstat | get added | each {|n| if $n == "-" { 0 } else { $n | into int } } | math sum | default 0)
        deleted: ($numstat | get deleted | each {|n| if $n == "-" { 0 } else { $n | into int } } | math sum | default 0)
        remote: (remote-state $branch)
        pr: (if $pr == null { null } else { $"#($pr.number) ($pr.state | str downcase)(if $pr.isDraft { ', draft' } else { '' })" })
      }
    }
}
