# `from junit`: JUnit XML test reports as the table `from tap` gives.
#
#   use ~/nux/junit *
#   ^bun test --reporter=junit --reporter-outfile=out.xml | complete | ignore
#   open --raw out.xml | from junit | where status == fail

# The text of an element's children: the details a <failure> carries.
def element-text [element: record]: nothing -> string {
  $element.content
  | default []
  | each {|child|
      if $child.tag == null {
        $child.content | default ""
      } else {
        element-text $child
      }
    }
  | str join ""
  | str trim
}

# Why a test failed: the message, the type, and the details, as far as
# the report gives them (Bun's give only the type).
def failure-text [failure: record]: nothing -> oneof<string, nothing> {
  let attributes = ($failure.attributes | default {})
  let parts = [
    ($attributes.message? | default "")
    (element-text $failure)
  ]
  | where $it != ""
  | uniq
  let parts = if ($parts | is-empty) {
    [($attributes.type? | default "")] | where $it != ""
  } else {
    $parts
  }
  if ($parts | is-empty) { null } else { $parts | str join "\n" | str trim }
}

# One row per <testcase> below this element. A <testsuite> named after its own
# file is the file, not a suite: it gives the file, not a step of the name.
def cases [element: record, suites: list<string>, file: any]: nothing -> list<record> {
  let attributes = ($element.attributes | default {})
  let children = ($element.content | default [] | where tag != null)
  match $element.tag {
    "testcase" => {
      let failure = ($children | where tag in [failure error] | get -o 0)
      let skipped = ($children | where tag == skipped | get -o 0)
      let todo = ($skipped != null and ($skipped.attributes.message? | default "" | str downcase) == "todo")
      let time = ($attributes.time? | default null)
      let line = ($attributes.line? | default null)
      [{
        name: ($suites | append $attributes.name | str join " > ")
        status: (
          if $failure != null { "fail" } else if $todo { "todo" } else if $skipped != null { "skip" } else { "pass" }
        )
        duration: (if $time == null { null } else { ($time | into float) * 1sec })
        file: ($attributes.file? | default $file)
        line: (if $line == null { null } else { $line | into int })
        error: (if $failure == null { null } else { failure-text $failure })
      }]
    }
    "testsuite" | "testsuites" => {
      let own_file = ($attributes.file? | default $file)
      let name = ($attributes.name? | default "")
      let is_step = (
        $element.tag == "testsuite" and $name != "" and $name != $own_file
      )
      let next = if $is_step { $suites | append $name } else { $suites }
      $children | each {|child| cases $child $next $own_file } | flatten
    }
    _ => []
  }
}

# Parse a JUnit XML test report into the test table of `from tap`: name,
# status (pass, fail, skip, todo), duration, file, line, error.
#
# Takes the XML as text (`open --raw report.xml`), already parsed (`open
# report.xml`), or the record `complete` makes of a command that printed it.
# Most runners write JUnit to a file: Bun (`--reporter=junit
# --reporter-outfile=out.xml`), Vitest (`--reporter=junit --outputFile=...`),
# Playwright (`--reporter=junit`, with PLAYWRIGHT_JUNIT_OUTPUT_NAME).
# Bun's report gives a failure's type but no message: run the failing tests
# again without the reporter to read why.
export def "from junit" []: any -> table {
  let input = $in
  let input = if ($input | describe) =~ '^record' and "stdout" in ($input | columns) {
    $input.stdout
  } else {
    $input
  }
  let root = if ($input | describe) == "string" {
    if $input !~ '<testsuites?\b' {
      let start = ($input | str substring 0..200)
      error make {msg: $"from junit: this is not a JUnit report \(no <testsuite>\). It starts: ($start)"}
    }
    # Whatever a runner printed before the report (Bun: its version line).
    let start = ($input | str index-of "<?xml")
    let start = if $start >= 0 { $start } else { $input | str index-of "<testsuite" }
    $input | str substring $start.. | from xml
  } else {
    $input
  }
  cases $root [] null
}
