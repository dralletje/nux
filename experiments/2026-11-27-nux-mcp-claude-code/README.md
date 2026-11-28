# nux mcp in Claude Code

## Question

Does `nux mcp` (nux as a stdio MCP server, no sessions, built in `~/projects/nux` on the
`development` branch, not committed) work with Claude Code here? Does an agent's code
reach nux with quotes, `$`, backticks and backslashes intact, with nothing escaped?

## Setup

- nux 0.4.0 plus the uncommitted `nux mcp` change (`src/mcp.rs`), built with
  `cargo build --release`, Rust 1.100.0 installed via rustup into `~/.cargo` (2026-11-27;
  there was no Rust toolchain on this machine before).
- `claude` at `/tmp/coder-script-data/bin/claude`, headless (`-p`), with an MCP config
  pointing at this repo's `target/release/nux mcp`, `--strict-mcp-config`, and only
  `mcp__nux__nux` / `mcp__nux__nux_help` allowed. `run.nu` writes that config into `work/`.
- Base commit: `384173d` (Version 0.4.0). The `nux mcp` code it tested was not committed
  at the time; it is in the commit that adds this folder (moved here from
  `dralletje/experiments` on 2026-11-28), possibly changed since.

- **Not containerized:** it ran a nux built from uncommitted changes against the `claude` installed here. A container can't recreate that build, and `claude` would need its own login.

## Method

- `cargo test --release`: 116 tests, including 5 new integration tests that run `nux mcp`
  over real JSON-RPC (tools list, code with quotes / `$` / backslashes, `cwd`, failing
  externals, the manual, cancelling a call).
- `run.nu`: `claude -p` with a task that writes a file full of quoting traps through the
  `nux` tool, then runs a failing command. Raw output: `stream.jsonl`.

## Results

- All 116 tests pass (one MCP test first failed on a wrong assumption in the test itself:
  a one-line parse error does not say "line 1").
- Claude Code started the server and listed it as `connected`, with tools `mcp__nux__nux`
  and `mcp__nux__nux_help`.
- The model never ran: the headless `claude` here is not logged in ("Not logged in · Please
  run /login"). So no agent call went through the tool yet.

## Conclusions

- The protocol side works with real Claude Code (initialize, tools/list) and, in tests,
  everything a call does.
- Still open: an agent actually using it. Needs `claude` logged in (or an API key) here, or
  `claude mcp add --scope user nux -- nux mcp` with the new binary installed and a fresh
  interactive session. Then compare against the CLI with `eval/nux-vs-bash` in the nux repo,
  and check the usage log (`nux-log`, `via: mcp`) for escaping errors that disappear.
