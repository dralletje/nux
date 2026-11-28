# `from eslint`: ESLint's problems as a table.
#
#   use ~/nux/eslint *
#   ^bunx eslint --format json src | complete | from eslint | where severity == error

# Parse `eslint --format json` into one row per problem: file, line, column,
# severity (error, warning), rule, message. A file that did not parse gives a
# row with rule null. No rows: no problems.
#
# Takes the record `complete` makes of the run (ESLint exits 1 when it finds
# errors), the JSON as text, or as data.
export def "from eslint" []: any -> table {
  let input = $in
  let input = if ($input | describe) =~ '^record' and "stdout" in ($input | columns) {
    if ($input.stdout | str trim | is-empty) {
      error make {msg: $"from eslint: no output on stdout. Ask for JSON: --format json. stderr: ($input.stderr? | default '' | str substring 0..300)"}
    }
    $input.stdout
  } else {
    $input
  }
  let files = if ($input | describe) == "string" {
    let start = ($input | str index-of "[")
    if $start < 0 {
      error make {msg: $"from eslint: this is not ESLint's JSON. It starts: ($input | str substring 0..300)"}
    }
    $input | str substring $start.. | from json
  } else {
    $input
  }
  $files
  | each {|file|
      $file.messages
      | each {|problem|
          {
            file: $file.filePath
            line: ($problem.line? | default null)
            column: ($problem.column? | default null)
            severity: (if $problem.severity == 2 { "error" } else { "warning" })
            rule: ($problem.ruleId? | default null)
            message: $problem.message
          }
        }
    }
  | flatten
}
