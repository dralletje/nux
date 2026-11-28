# Run Claude Code headless with only the nux MCP tools, on a task full of quotes,
# `$` and backslashes, and record which tools it called and what came back.
# Run with: nux -r 'nux mcp e2e' < run.nu   (from this folder, after
# `cargo build --release` in the repo: it uses that build, not the installed nux)
let dir = (pwd)
let nux_bin = (^git rev-parse --show-toplevel | str trim | path join target release nux)
let work = $"($dir)/work"
mkdir $work
{mcpServers: {nux: {type: stdio, command: $nux_bin, args: [mcp]}}}
| to json
| save --force $"($work)/mcp.json"
let prompt = r#'Use only the nux MCP tools. First read nux_help. Then, in one nux call:
1. write a file quotes.txt in the current directory containing exactly these three lines:
   it's a "test"
   $HOME stays literal, and so does `backticks` and \n
   NU
2. read it back and show its lines as a table with their lengths.
Finally run a command that fails: ^ls /does/not/exist, and tell me what nux reported.'#
cd $work
let out = (
    ^claude -p $prompt --mcp-config $"($work)/mcp.json" --strict-mcp-config
    --allowedTools "mcp__nux__nux,mcp__nux__nux_help" --disallowedTools "Bash,Write,Edit,Read"
    --model sonnet --output-format stream-json --verbose
    | complete
)
$out.stdout | save --force $"($dir)/stream.jsonl"
let events = ($out.stdout | lines | where $it != "" | each {|l| $l | from json })
let calls = (
    $events
    | where type == assistant
    | each {|e| $e.message.content | where type == tool_use | each {|t| {tool: $t.name, input: ($t.input | to json --raw)} } }
    | flatten
)
let results = (
    $events
    | where type == user
    | each {|e| $e.message.content | where type == tool_result | each {|t| {is_error: ($t.is_error? | default false), text: ($t.content | to json --raw | str substring 0..300)} } }
    | flatten
)
let final = ($events | where type == result | last)
{
    calls: $calls
    results: $results
    file: (open --raw $"($work)/quotes.txt")
    answer: $final.result
    cost: $final.total_cost_usd
    turns: $final.num_turns
}
