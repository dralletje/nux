# A JavaScript monorepo's packages, and which of them a change reaches: `nux/workspaces`.
# Not loaded in every call: `use nux/workspaces`, then `workspaces` and `workspaces affected`.
#
# For any package manager (pnpm, npm, Yarn, Bun): it reads package.json's `workspaces` and
# pnpm-workspace.yaml itself, and runs none of them.

# The workspace globs: package.json's `workspaces` (a list, or Yarn's {packages}), else
# pnpm-workspace.yaml's `packages`. Those starting with `!` leave folders out.
def globs [root: string]: nothing -> any {
  let manifest = ($root | path join package.json)
  let listed = if ($manifest | path exists) { open $manifest | get workspaces? } else { null }
  let listed = if ($listed | describe) =~ '^record' { $listed.packages? | default [] } else { $listed }
  if $listed != null { return $listed }
  let pnpm = ($root | path join pnpm-workspace.yaml)
  if ($pnpm | path exists) { return (open $pnpm | get packages? | default []) }
  error make {msg: "workspaces: this is no monorepo", help: $"Neither ($manifest) has `workspaces` nor is there a pnpm-workspace.yaml next to it."}
}

# Whether other packages get this package's types from its build: `types`, `typings` or an
# `exports` condition `types` that names a .d.ts file. Those must be built before the
# packages that use them can typecheck.
def types-from-build [manifest: record]: nothing -> bool {
  let in_exports = {|value|
    # Every `types` anywhere under `exports`, however deep the conditions go.
    $value | to json --raw | parse --regex '"types":"(?<path>[^"]+)"' | get path
  }
  [$manifest.types? $manifest.typings?]
  | append (do $in_exports ($manifest.exports? | default {}))
  | where $it != null
  | any {|path| $path =~ '\.d\.[cm]?ts$' }
}

# The packages of the monorepo the current folder is in, one row each: name, path (from the
# repository's root), uses (the workspace packages it depends on, in any kind of
# dependencies), scripts (their names), built_types (true when other packages typecheck
# against its build: build it first).
@search-terms monorepo workspace packages "package.json" dependencies
@example "Who uses a package" { workspaces | where "@acme/core" in $it.uses | get name }
@example "Which packages have no test script" { workspaces | where "test" not-in $it.scripts | get name }
export def main []: nothing -> table<name: string, path: string, uses: list<string>, scripts: list<string>, built_types: bool> {
  let root = (^git rev-parse --show-toplevel | str trim)
  let patterns = (globs $root)
  let manifests = {|patterns|
    $patterns | each {|pattern| glob ($root | path join $pattern package.json) --exclude [**/node_modules/**] } | flatten
  }
  let left_out = (do $manifests ($patterns | where $it starts-with '!' | each { str substring 1.. }))
  let found = (
    do $manifests ($patterns | where $it !~ '^!')
    | uniq
    | where $it not-in $left_out
    | each {|file| {file: $file, manifest: (open $file)} }
    | where {|entry| $entry.manifest.name? != null }
  )
  let names = ($found | get manifest.name)
  $found | each {|entry|
    let manifest = $entry.manifest
    let dependencies = (
      [dependencies devDependencies peerDependencies optionalDependencies]
      | each {|kind| $manifest | get --optional $kind | default {} | columns }
      | flatten
      | uniq
    )
    {
      name: $manifest.name
      path: ($entry.file | path dirname | path relative-to $root)
      uses: ($dependencies | where $it in $names)
      scripts: ($manifest.scripts? | default {} | columns)
      built_types: (types-from-build $manifest)
    }
  } | sort-by path
}

# The branch this one is compared with when none is given: origin's default branch, else
# main, else master.
def default-base []: nothing -> string {
  let origin = (^git symbolic-ref --quiet --short refs/remotes/origin/HEAD | complete)
  if $origin.exit_code == 0 { return ($origin.stdout | str trim) }
  let local = (^git branch '--format=%(refname:short)' | lines)
  if "main" in $local { "main" } else if "master" in $local { "master" } else {
    error make {msg: "workspaces affected: no main or master branch to compare with", help: "Name one: workspaces affected <branch or commit>"}
  }
}

# The packages a change reaches: those with changed files, and every package that uses one
# of them, however indirectly. One row each: name, path, why ("changed", or "uses <name>":
# the package through which it is reached), files (how many of the changed files are in it),
# scripts, build_first (true when it gives its types from a build and a reached package uses
# it: build it before typechecking those).
#
# The change is what the branch did since it left `base` (`base...HEAD`), plus what is
# changed or new in the working tree. Changed files in no package (the root's lockfile,
# CI config) reach nothing here; look at them yourself.
@search-terms monorepo affected changed "what to test" "what to build"
@example "What to test after this branch" { workspaces affected | where "test" in $it.scripts | get name }
@example "What the last commit reaches" { workspaces affected HEAD~1 }
export def affected [
  base?: string # the branch or commit the change is from (default: origin's default branch, else main or master)
]: nothing -> table<name: string, path: string, why: string, files: int, scripts: list<string>, build_first: bool> {
  let root = (^git rev-parse --show-toplevel | str trim)
  let base = ($base | default (default-base))
  let all = (main)
  let changed = (
    ^git -C $root diff --name-only $"($base)...HEAD" | lines
    | append (^git -C $root diff --name-only HEAD | lines)
    | append (^git -C $root ls-files --others --exclude-standard | lines)
    | where $it != ""
    | uniq
  )
  # Each file to the package with the longest path that holds it.
  let owners = ($changed | each {|file|
    $all
    | where {|w| $file | str starts-with $"($w.path)/" }
    | sort-by { $in.path | str length } --reverse
    | get 0?.name?
  } | compact)
  mut reached = ($owners | uniq | each {|name| {name: $name, why: "changed"} })
  mut grew = true
  while $grew {
    $grew = false
    let known = ($reached | get name)
    for w in ($all | where name not-in $known) {
      let through = ($w.uses | where $it in $known | get 0?)
      if $through != null {
        $reached ++= [{name: $w.name, why: $"uses ($through)"}]
        $grew = true
      }
    }
  }
  let reached = $reached
  let names = ($reached | get name)
  $reached | each {|r|
    let w = ($all | where name == $r.name | first)
    let users = ($all | where {|other| $other.name in $names and $r.name in $other.uses })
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
