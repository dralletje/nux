# Run a check on every commit of a range: `nux/check-commits`. Not loaded in every call:
# `use nux/check-commits`, then `check-commits <range> { ... }`.

# Check out each commit of a range in turn (oldest first), run the check at the repository's
# root, and give one row per commit: commit, subject, and what the check returned. A record's
# fields become columns; any other value is the column `result`. A check that fails gives its
# message in the column `error`, and the next commit still runs. Every row has every column.
#
# It checks the commits out in this working tree, so that what is not in git (node_modules,
# a build's cache) is there for the check. So it refuses a working tree with changes to
# tracked files, and goes back to the branch (or commit) it started on when it is done, also
# when a check or a checkout fails.
@search-terms bisect "every commit" "each commit" "which commit broke" regression
@example "Which commit made tsc fail (after use nux/report)" {
  check-commits main..HEAD {
    {errors: (^npx tsc --noEmit | complete | report tsc | length)}
  }
}
@example "Do the tests pass on every commit" {
  check-commits HEAD~5..HEAD {
    ^cargo test | complete | get exit_code
  }
}
export def main [
  range: string  # the commits to check, as git takes them: main..HEAD, HEAD~3..
  check: closure # gets the commit's row {commit, subject}; returns a record or a value
]: nothing -> table {
  let root = (^git rev-parse --show-toplevel | str trim)
  cd $root
  let changed = (^git status --porcelain --untracked-files=no | str trim)
  if $changed != "" {
    error make {msg: "check-commits: the working tree has changes; commit or stash them first", help: $changed}
  }
  let branch = (^git symbolic-ref --quiet --short HEAD | complete | get stdout | str trim)
  let start = if $branch != "" { $branch } else { ^git rev-parse HEAD | str trim }
  let commits = (
    ^git log --reverse --format=%H%x09%s $range
    | lines
    | where $it != ""
    | parse "{hash}\t{subject}"
  )
  let rows = try {
    $commits | each {|commit|
      ^git checkout --quiet $commit.hash
      let row = {commit: ($commit.hash | str substring 0..<7), subject: $commit.subject}
      let outcome = try {
        let value = (do $check $row)
        if ($value | describe) =~ '^record' { $value } else { {result: $value} }
      } catch {|failure|
        {error: $failure.msg}
      }
      $row | merge $outcome
    }
  } catch {|failure|
    ^git checkout --quiet $start
    error make {msg: $"check-commits: stopped, and went back to ($start)", help: $failure.msg}
  }
  ^git checkout --quiet $start
  # The same columns on every row, so it stays a table.
  let columns = ($rows | each { columns } | flatten | uniq)
  let empty = ($columns | reduce --fold {} {|name, record| $record | insert $name null })
  $rows | each {|row| $empty | merge $row }
}
