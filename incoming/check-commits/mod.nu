# `check-commits`: run a check on every commit of a range, as a table.
#
#   use ~/nux/check-commits
#   check-commits main..HEAD {
#     {server: (cd apps/server; ^bunx tsc --noEmit -p . | complete | get stdout | from tsc | length)}
#   }

# Check out each commit of a range in turn (oldest first), run the check at
# the repository root, and give one row per commit: commit, subject, and what
# the check returned. A record's fields become columns; any other value is
# the column `result`. A check that fails gives its message in `error` and
# the next commit still runs.
#
# Refuses a working tree with changes, and goes back to the branch (or
# commit) it started on when it is done, also after a failed check.
#
# The module's `main`: `use ~/nux/check-commits` calls it `check-commits`.
export def main [
  range: string       # commits to check, as git takes them: main..HEAD, HEAD~3..
  check: closure      # gets the commit's row {commit, subject}; returns a record or a value
]: nothing -> table {
  let root = (^git rev-parse --show-toplevel | str trim)
  cd $root
  let changed = (^git status --porcelain --untracked-files=no | str trim)
  if $changed != "" {
    error make {msg: $"check-commits: the working tree has changes; commit or stash them first:\n($changed)"}
  }
  let branch = (^git symbolic-ref -q --short HEAD | complete | get stdout | str trim)
  let start = if $branch != "" { $branch } else { ^git rev-parse HEAD | str trim }
  let commits = (
    ^git log --reverse --format=%H%x09%s $range
    | lines
    | where $it != ""
    | parse "{hash}\t{subject}"
  )
  mut rows = []
  for commit in $commits {
    ^git checkout -q $commit.hash
    let row = {commit: ($commit.hash | str substring 0..7), subject: $commit.subject}
    let outcome = try {
      let value = (do $check $row)
      if ($value | describe) =~ '^record' { $value } else { {result: $value} }
    } catch {|failure|
      {error: $failure.msg}
    }
    cd $root
    $rows = ($rows | append ($row | merge $outcome))
  }
  ^git checkout -q $start
  # The same columns on every row, so it stays a table.
  let columns = ($rows | each { columns } | flatten | uniq)
  let empty = ($columns | each {|name| {$name: null} } | into record)
  $rows | each {|row| $empty | merge $row }
}
