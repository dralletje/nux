# `from playwright`: a Playwright run as the table `from tap` gives, plus the
# project and the retries it took.
#
#   use ~/nux/playwright *
#   ^bunx playwright test --reporter=json | complete | from playwright
#   | where status == fail or retries > 0

# The report, from a `complete` record, JSON text, or JSON already parsed.
def report []: any -> record {
  let input = $in
  let input = if ($input | describe) =~ '^record' and "stdout" in ($input | columns) {
    $input.stdout
  } else {
    $input
  }
  if ($input | describe) != "string" { return $input }
  # Whatever the run printed before the report.
  let start = ($input | str index-of "{")
  if $start < 0 or $input !~ '"suites"' {
    let shown = ($input | str substring 0..300)
    error make {msg: $"from playwright: no JSON report. Ask for it: --reporter=json. It starts: ($shown)"}
  }
  $input | str substring $start.. | from json
}

# One row per test (a spec in one project) below this suite. A suite titled
# with its own file is the file, not a step of the name.
def rows [suite: record, steps: list<string>]: nothing -> list<record> {
  let title = ($suite.title? | default "")
  let steps = if $title == "" or $title == ($suite.file? | default "") {
    $steps
  } else {
    $steps | append $title
  }
  let own = (
    $suite.specs?
    | default []
    | each {|spec|
        $spec.tests
        | each {|test|
            let results = ($test.results? | default [])
            let last = ($results | last | default {})
            let failed = ($results | where status in [failed timedOut interrupted] | last | default null)
            let status = match $test.status {
              "expected" => (if $test.expectedStatus == "skipped" { "skip" } else { "pass" })
              "flaky" => "pass"
              "skipped" => "skip"
              _ => "fail"
            }
            let error = if $failed == null or $status == "skip" {
              null
            } else {
              $failed.errors?
              | default []
              | each {|e| $e.message? | default ($e.value? | default "") }
              | str join "\n\n"
              | ansi strip
              | str trim
            }
            {
              name: ($steps | append $spec.title | str join " > ")
              status: $status
              duration: (if $last.duration? == null { null } else { $last.duration * 1ms })
              file: $spec.file
              line: $spec.line
              error: (if $error == "" { null } else { $error })
              project: ($test.projectName? | default null)
              retries: ([0 (($results | length) - 1)] | math max)
            }
          }
      }
    | flatten
  )
  let nested = ($suite.suites? | default [] | each {|child| rows $child $steps } | flatten)
  $own | append $nested
}

# Parse Playwright's JSON report into the test table of `from tap`: name,
# status (pass, fail, skip), duration, file, line, error; and project, and
# retries (a test that passed on a retry is flaky: status pass, retries > 0).
#
# Takes the record `complete` makes of a run with --reporter=json, the JSON
# as text, or as data (`open report.json`). The duration and error are those
# of the last attempt, and of the last failed one.
export def "from playwright" []: any -> table {
  let report = ($in | report)
  let found = ($report.suites | each {|suite| rows $suite [] } | flatten)
  let errors = ($report.errors? | default [])
  if ($found | is-empty) and ($errors | is-not-empty) {
    let messages = ($errors | each {|e| $e.message? | default "" } | str join "\n" | ansi strip)
    error make {msg: $"from playwright: no tests ran. The run reports: ($messages)"}
  }
  $found
}
