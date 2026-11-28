# `nux mistakes`: the errors nux calls keep running into, from nux's log.
#
#   use ~/nux/mistakes *
#   nux mistakes                       the last week, most frequent first
#   nux mistakes --since 1day | first 5
#   nux mistakes --calls               the failed calls themselves

# The first line of an error that says what went wrong, without the
# `Error:` prefix and the place in the code.
def headline []: string -> string {
  $in
  | lines
  | where $it !~ '^\s*(line \d+|in .*line \d+|Kept from this call|Get one back)'
  | get -o 0
  | default ""
  | str replace -r '^Error:\s*' ''
  # The code is a column of its own.
  | str replace -r '\s*\(nu::[\w:]+\)\s*$' ''
  | str trim
}

# The failed nux calls of a period, grouped by the error: error (its code,
# or "external command" for a command that exited non-zero), times, last
# (when it last happened), message (the latest one's first line) and
# example (the code of that call). Most frequent first: these are what
# `nux help` could warn about.
#
# With --calls, one row per failed call instead: at, error, message, code,
# cwd.
export def "nux mistakes" [
  --since: duration = 1wk   # how far back to look
  --calls                   # the failed calls, not grouped
]: nothing -> table {
  let failed = (
    nux-log --since $since
    # A try-nu is there to see what fails: not a mistake.
    | where kind == eval and outcome in [error external_failed]
    | each {|call|
        {
          at: $call.at
          error: (if $call.outcome == "external_failed" { "external command" } else { $call.error_code | default "other" })
          message: ($call.text? | default "" | headline)
          code: ($call.code? | default "")
          cwd: ($call.cwd? | default null)
        }
      }
  )
  if $calls { return ($failed | sort-by at --reverse) }
  $failed
  | group-by error --to-table
  | each {|group|
      let latest = ($group.items | sort-by at | last)
      {
        error: $group.error
        times: ($group.items | length)
        last: $latest.at
        message: $latest.message
        example: $latest.code
      }
    }
  | sort-by times last --reverse
}
