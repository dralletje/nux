# `workspaces` and `workspaces affected`: a Bun/npm/pnpm monorepo's packages, and which
# of them a change reaches.
#
#   use ~/nux/workspaces
#   workspaces
#   workspaces affected             what main...HEAD reaches
#   workspaces affected HEAD~1      what the last commit reaches

# The workspace globs: package.json's `workspaces` (a list, or {packages}),
# else pnpm-workspace.yaml's `packages`.
def globs [root: string]: nothing -> list<string> {
  let package = (open $"($root)/package.json")
  let listed = ($package.workspaces? | default null)
  if ($listed | describe) =~ '^record' { return $listed.packages }
  if $listed != null { return $listed }
  let pnpm = $"($root)/pnpm-workspace.yaml"
  if ($pnpm | path exists) { return (open $pnpm | get packages) }
  []
}

# Whether a package hands its types out of a build (`dist/` and the like):
# then the packages using it typecheck against its last build.
def types-from-build [package: record]: nothing -> bool {
  let declared = (
    [$package.types? $package.typings?]
    | append ($package.exports? | default {} | if ($in | describe) =~ '^record' { values } else { [] } | each {|e| if ($e | describe) =~ '^record' { $e.types? } else { null } })
    | where $it != null
  )
  $declared | any {|path| $path =~ '\.d\.ts$' }
}

# The packages of the monorepo the current folder is in: name, path
# (from the root), uses (the workspace packages it depends on), scripts, and
# built_types (true when other packages get its types from its build, so it
# must be built before they typecheck).
#
# The module's `main`: `use ~/nux/workspaces` calls it `workspaces`.
export def main []: nothing -> table {
  let root = (^git rev-parse --show-toplevel | str trim)
  let found = (
    globs $root
    | each {|pattern| glob $"($root)/($pattern)/package.json" --exclude [**/node_modules/**] }
    | flatten
    | uniq
    | each {|file| {file: $file, package: (open $file)} }
    | where {|entry| $entry.package.name? != null }
  )
  let names = ($found | get package.name)
  $found
  | each {|entry|
      let package = $entry.package
      let dependencies = (
        [($package.dependencies? | default {}) ($package.devDependencies? | default {}) ($package.peerDependencies? | default {})]
        | each { columns }
        | flatten
        | uniq
      )
      {
        name: $package.name
        path: ($entry.file | path dirname | path relative-to $root)
        uses: ($dependencies | where $it in $names)
        scripts: ($package.scripts? | default {} | columns)
        built_types: (types-from-build $package)
      }
    }
}

# The packages a change reaches: those with changed files, and every package
# that uses one of them, however indirectly. One row each: name, path, why
# ("changed", or "uses <name>"), files (changed in it), scripts, and
# build_first: true when it gives its types from a build and a reached
# package uses it — build it before typechecking those.
#
# The change is `<since>...HEAD` (what the branch did since it left
# <since>), plus what is changed in the working tree.
export def affected [since: string = "main"]: nothing -> table {
  let root = (^git rev-parse --show-toplevel | str trim)
  let all = (main)
  let changed = (
    ^git diff --name-only $"($since)...HEAD"
    | lines
    | append (^git diff --name-only HEAD | lines)
    | where $it != ""
    | uniq
  )
  # Each file to the package with the longest path that holds it.
  let owners = (
    $changed
    | each {|file|
        $all
        | where {|w| $file | str starts-with $"($w.path)/" }
        | sort-by { $in.path | str length } --reverse
        | get -o 0.name
      }
    | where $it != null
  )
  let direct = ($owners | uniq)
  mut reached = ($direct | each {|name| {name: $name, why: "changed"} })
  mut grew = true
  while $grew {
    $grew = false
    let known = ($reached | get name)
    for w in ($all | where name not-in $known) {
      let through = ($w.uses | where $it in $known | get -o 0)
      if $through != null {
        $reached = ($reached | append {name: $w.name, why: $"uses ($through)"})
        $grew = true
      }
    }
  }
  let reached_names = ($reached | get name)
  $reached
  | each {|r|
      let w = ($all | where name == $r.name | first)
      let users = ($all | where {|other| $other.name in $reached_names and $r.name in $other.uses } | get name)
      {
        name: $r.name
        path: $w.path
        why: $r.why
        files: ($owners | where $it == $r.name | length)
        scripts: $w.scripts
        build_first: ($w.built_types and ($users | is-not-empty))
      }
    }
}
