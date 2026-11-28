# The usage log: what was asked of nux, by whom, and how it went (written by
# src/usage_log.rs; the TypeScript nux wrote the same format, without `runner`):
# `nux/nux-log`. Not loaded in every call: `use nux/nux-log`, then `nux-log`, `nux-log mistakes`.

# The calls made to nux, oldest first: one row per call, by every agent on this machine.
#
# Columns: at, runner (which nux: "nux-rs <version>", or "nux-ts" for the TypeScript one),
# kind (eval, try-nu, help, find, invalid; nux had guide until 0.2, the TypeScript nux also
# had stop and list),
# outcome (ok, error, external_failed, usage_error, start_failed, caller_killed, or
# unfinished: still running, or killed outright; the TypeScript nux also had timeout and
# session_failed), duration, reason, code, error_code, text (the reply: the call's result or
# its error), stdout and stderr (everything the caller got to see on each, the reply
# included: what `print` printed, the `stderr (cmd): ...` lines, what external commands
# wrote themselves; for a stopped call what it printed until then; null in entries written
# before nux logged them, and when the stream was a terminal), conversation, cwd, argv, pid, id; and, filled only by the
# TypeScript nux (null for the Rust one): session, session_named, timeout_seconds, json.
@example "what failed today, and why it was run" { nux-log | where outcome not-in [ok unfinished] | select at outcome reason code text }
@example "which commands agents look up" {
  nux-log --since 7day
  | where kind in [help find]
  | get argv
  | each { str join " " }
  | uniq --count
  | sort-by count --reverse
}
@example "how often a reason is given" {
  nux-log --since 7day
  | where kind == eval
  | each { $in.reason != null }
  | uniq --count
}
@example "the two versions side by side" {
  nux-log --since 1day
  | where kind == eval
  | group-by runner --to-table
  | each {|group|
      {
        runner: $group.runner
        calls: ($group.items | length)
        failed: ($group.items | where outcome not-in [ok unfinished] | length)
      }
    }
}
export def main [
  --since: duration = 1day # how far back to look
  --dir: path              # the log's directory (default: $env.NUX_LOG_DIR, else ~/.local/state/nux/log)
]: nothing -> table {
  let dir = ($dir | default ($env.NUX_LOG_DIR? | default ($nu.home-dir | path join .local state nux log)))
  let from = (date now) - $since
  # One file per UTC day, named after it.
  let first_day = ($from | date to-timezone UTC | format date "%Y-%m-%d")
  let files = (glob ($dir | path join "*.jsonl") | where {|file| ($file | path parse | get stem) >= $first_day } | sort)
  # One parse per file. A line that is not JSON (a write cut short) would make that fail:
  # then line by line, leaving such lines out.
  let lines = ($files | each {|file|
    let text = (open --raw $file)
    try { $text | from json --objects } catch {
      $text | lines | each {|line| try { $line | from json } catch { null } } | compact
    }
  } | flatten)
  let no_end = {duration_ms: null, ok: null, outcome: "unfinished", error_code: null, text: null, stdout: null, stderr: null}
  $lines
  | group-by id --to-table
  | each {|call|
      let start = ($call.items | where event == "start" | get 0?)
      if $start == null { return null }
      let end = ($call.items | where event == "end" | get 0? | default $no_end)
      {
        at: ($start.at | into datetime)
        runner: ($start.runner? | default "nux-ts")
        kind: $start.kind
        outcome: $end.outcome
        duration: (if $end.duration_ms == null { null } else { $end.duration_ms * 1ms })
        reason: $start.reason
        code: $start.code
        error_code: $end.error_code
        text: $end.text
        stdout: $end.stdout?
        stderr: $end.stderr?
        session: $start.session?
        session_named: $start.session_named?
        conversation: $start.conversation
        cwd: $start.cwd
        argv: $start.argv
        timeout_seconds: $start.timeout_seconds?
        json: $start.json?
        pid: $start.pid
        id: $start.id
      }
    }
  | compact
  | where at >= $from
  | sort-by at
}

# The failed calls of a period, grouped by what went wrong: what nux's manual could warn
# about. One row per kind: error, times, last (when it last happened), message (the latest
# one's first line) and example (that call's code); most frequent first.
#
# `error` is the error's code (`nu::parser::unclosed_delimiter`), "external command" for an
# external command that failed, else the command that raised it (`edit-file`,
# `report eslint`, `JavaScript`), else "other". Calls of try-nu are left out: failing is what they are for.
#
# With --calls: one row per failed call instead, newest first: at, error, message, code, cwd.
@example "the mistakes of the last week, most frequent first" { nux-log mistakes --since 7day | first 10 | select error times message }
@example "the failed calls themselves, for one kind of error" { nux-log mistakes --calls | where error == "nu::parser::unclosed_delimiter" | get code }
export def mistakes [
  --since: duration = 1day # how far back to look
  --dir: path              # the log's directory (as for nux-log)
  --calls                  # the failed calls, not grouped
]: nothing -> table {
  let failed = (
    main --since $since --dir $dir
    | where kind == eval and outcome in [error external_failed]
    | each {|call|
        let text = ($call.text? | default "")
        # The first line that says what went wrong, without `Error:` (sometimes twice) and
        # the code, which is a column of its own.
        let message = (
          $text | lines | where $it !~ '^\s*(line \d+|in .*line \d+|Kept from this call|Get one back)' | get 0? | default ""
          | str replace --regex '^(?:Error:\s*)+' '' | str replace --regex '\s*\(nu::[\w:]+\)\s*$' '' | str trim
        )
        let code = ($call.error_code? | default ($text | parse --regex '(?<code>nu::[\w:]+)' | get 0?.code?))
        let error = if $call.outcome == "external_failed" or $code == "nu::shell::external_command" or $message =~ '^`\^.*` exited with code \d+' {
          "external command"
        } else if $code != null {
          $code
        } else {
          $message | parse --regex '^(?<who>[\w-]+(?: [\w-]+)?):' | get 0?.who? | default "other"
        }
        {at: $call.at, error: $error, message: $message, code: ($call.code? | default ""), cwd: ($call.cwd? | default null)}
      }
  )
  if $calls { return ($failed | sort-by at --reverse) }
  $failed
  | group-by error --to-table
  | each {|group|
      let latest = ($group.items | sort-by at | last)
      {error: $group.error, times: ($group.items | length), last: $latest.at, message: $latest.message, example: $latest.code}
    }
  | sort-by times last --reverse
}
