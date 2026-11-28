# `from bun-test`: a `bun test` run as the table `from tap` gives.
#
#   use ~/nux/bun *
#   ^bun test --reporter=junit --reporter-outfile=/dev/stdout
#   | complete
#   | from bun-test
#   | where status == fail

use ../junit *

# Bun's console output (stderr) as {file, name, error}, one per failed test:
# the lines above each `(fail) name`, without the source excerpt and stack.
def bun-failures [text: string]: nothing -> list<record> {
  mut failures = []
  mut file: any = null
  mut block = []
  for line in ($text | ansi strip | lines) {
    let result = ($line | parse --regex '^\((?<status>pass|fail|skip|todo)\) (?<name>.*?)(?: \[[\d.]+m?s\])?$')
    if ($result | is-not-empty) {
      if $result.0.status == "fail" {
        let error = (
          $block
          | where {|l| not ($l =~ '^\s*\d+ \| ' or $l =~ '^\s*\^\s*$' or $l =~ '^\s+at ') }
          | str join "\n"
          | str trim
        )
        $failures = ($failures | append {file: $file, name: $result.0.name, error: $error})
      }
      $block = []
    } else if $line =~ '^\S.*\.\w+:$' and not ($line =~ '^error:') {
      # Relative to where bun ran, as the report may not be: compare expanded.
      $file = ($line | str substring 0..-2 | path expand)
      $block = []
    } else {
      $block = ($block | append $line)
    }
  }
  $failures
}

# Parse a `bun test` run into the test table of `from tap`: name, status
# (pass, fail, skip, todo), duration, file, line, error.
#
# Bun's JUnit report has every test, but gives a failure's type alone; its
# console output has the messages, but no line for a test that passed. This
# takes both from one `complete` record: the report on stdout, the console
# on stderr.
export def "from bun-test" []: record -> table {
  let run = $in
  if ($run.stdout? | default "") !~ '<testsuites?\b' {
    let hint = "Ask for the report on stdout: --reporter=junit --reporter-outfile=/dev/stdout, and put `complete` before this."
    let start = ($run.stderr? | default "" | str substring 0..300)
    error make {msg: $"from bun-test: no JUnit report on stdout. ($hint) stderr starts: ($start)"}
  }
  let failures = bun-failures ($run.stderr? | default "")
  $run.stdout
  | from junit
  | each {|row|
      if $row.status != "fail" {
        $row
      } else {
        let file = if $row.file == null { null } else { $row.file | path expand }
        let found = (
          $failures
          | where name == $row.name and ($it.file == null or $file == null or $it.file == $file)
          | get -o 0
        )
        if $found == null or $found.error == "" { $row } else { $row | update error $found.error }
      }
    }
}
