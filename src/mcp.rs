//! `nux mcp`: nux as an MCP server (stdio), so that code reaches nux as a JSON string, with
//! nothing for a shell to quote or escape.
//!
//! No sessions: every call of the `nux` tool runs this same binary as a child, with the code
//! on its stdin, exactly as `nux -r <reason> <<'NU'` would. So a call is as fresh as on the
//! command line, and everything nux does per call (the usage log, ending the processes a call
//! started, `kept`) works unchanged. The child's stdout and stderr share one pipe, so they
//! come back interleaved, as a terminal would show them.
//!
//! The protocol: JSON-RPC 2.0, one message per line on stdin and stdout. Calls run each on a
//! thread of their own, so that several can run at once and a cancellation is seen.

use std::{
    collections::{HashMap, HashSet},
    io::{BufRead, Read, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex, mpsc},
    time::Duration,
};

use serde_json::{Value, json};

/// Set for the children, so that `nux help` speaks of the tools instead of the command line,
/// and the usage log says where a call came from.
pub const VIA_ENV: &str = "NUX_VIA";
pub const VIA_MCP: &str = "mcp";

/// Protocol versions this server speaks; it answers with the client's when it is one of them.
const PROTOCOL_VERSIONS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

/// What a reply may hold. nux keeps a value to at most 10 KiB already; this is for what
/// external commands write straight out (inside a loop, say): the start and the end are kept.
const REPLY_LIMIT: usize = 64 * 1024;

/// After the child exits, how long to wait for the rest of its output. A process it started
/// in the background may hold the pipe open for ever; its output after that is not waited for.
const DRAIN_AFTER_EXIT: Duration = Duration::from_secs(2);

const INSTRUCTIONS: &str = "nux runs commands and Nushell code. Its `nux` tool takes the code as \
a plain string: nothing is quoted or escaped for a shell. Every call is a fresh Nushell with \
nux's own commands. Before the first `nux` call, call `nux_help` without arguments once and read \
all of it: it is the manual, and nux is not plain Nushell.";

const NUX_DESCRIPTION: &str = "Run Nushell code with nux's own commands (search, git as tables, \
ast-find, wait-for, ports, py, js, ...). `code` is the code as it is: no shell, nothing to quote \
or escape. Every call is a fresh Nushell: nothing carries over, except what is kept (`kept`). It \
runs in the project's directory, or in `cwd`. The value of every statement comes back for \
reading; a failing external command fails the call. Read `nux_help` before the first call.";

const HELP_DESCRIPTION: &str = "nux's manual. Without arguments: all of it, to read once before \
the first `nux` call. With `command`: that command's usage, flags and examples (`str replace`, \
`git log`). With `find`: the commands whose name or description mentions a word.";

fn tools() -> Value {
    json!([
        {
            "name": "nux",
            "title": "nux",
            "description": NUX_DESCRIPTION,
            "inputSchema": {
                "type": "object",
                "properties": {
                    "code": {"type": "string", "description": "Nushell code, as it is. Several lines are fine."},
                    "reason": {"type": "string", "description": "Why, in a few words."},
                    "cwd": {"type": "string", "description": "Directory to run in, when not the project's. Relative to the project's."}
                },
                "required": ["code"],
                "additionalProperties": false
            }
        },
        {
            "name": "nux_help",
            "title": "nux help",
            "description": HELP_DESCRIPTION,
            "inputSchema": {
                "type": "object",
                "properties": {
                    "command": {"type": "string", "description": "A command's full name, e.g. `str replace`."},
                    "find": {"type": "string", "description": "A word to look for in commands' names and descriptions."}
                },
                "additionalProperties": false
            },
            "annotations": {"readOnlyHint": true}
        }
    ])
}

/// Writes messages to stdout, one per line, from any thread.
#[derive(Clone)]
struct Out(Arc<Mutex<std::io::Stdout>>);

impl Out {
    fn send(&self, message: &Value) {
        let mut out = self.0.lock().unwrap_or_else(|e| e.into_inner());
        let _ = writeln!(out, "{message}");
        let _ = out.flush();
    }

    fn result(&self, id: &Value, result: Value) {
        self.send(&json!({"jsonrpc": "2.0", "id": id, "result": result}));
    }

    fn error(&self, id: &Value, code: i64, message: &str) {
        self.send(&json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}}));
    }
}

/// The calls running now, by request id, and the ones cancelled (they get no reply).
#[derive(Default)]
struct Running {
    children: HashMap<String, u32>,
    cancelled: HashSet<String>,
}

type Shared = Arc<Mutex<Running>>;

fn key(id: &Value) -> String {
    id.to_string()
}

pub fn serve(args: &[String]) -> ! {
    if !args.is_empty() {
        eprintln!("Usage: nux mcp (an MCP server on stdin and stdout; it takes no arguments)");
        std::process::exit(2);
    }
    let out = Out(Arc::new(Mutex::new(std::io::stdout())));
    let running: Shared = Arc::default();
    let home = project_dir();

    for line in std::io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let message: Value = match serde_json::from_str(&line) {
            Ok(message) => message,
            Err(e) => {
                out.error(&Value::Null, -32700, &format!("Parse error: {e}"));
                continue;
            }
        };
        // A batch (an older protocol version allowed them): each message on its own.
        let messages = match message {
            Value::Array(list) => list,
            one => vec![one],
        };
        for message in messages {
            handle(message, &out, &running, &home);
        }
    }

    // The client went away: end what still runs.
    let pids: Vec<u32> = running.lock().unwrap_or_else(|e| e.into_inner()).children.values().copied().collect();
    for pid in pids {
        terminate(pid);
    }
    std::process::exit(0)
}

fn handle(message: Value, out: &Out, running: &Shared, home: &Path) {
    let method = message.get("method").and_then(Value::as_str).unwrap_or_default().to_string();
    let params = message.get("params").cloned().unwrap_or(Value::Null);
    let Some(id) = message.get("id").cloned() else {
        // A notification.
        if method == "notifications/cancelled"
            && let Some(request) = params.get("requestId")
        {
            let mut state = running.lock().unwrap_or_else(|e| e.into_inner());
            let request = key(request);
            if let Some(pid) = state.children.get(&request).copied() {
                state.cancelled.insert(request);
                terminate(pid);
            }
        }
        return;
    };
    if message.get("method").is_none() {
        // A response to a request of ours; this server sends none.
        return;
    }
    match method.as_str() {
        "initialize" => {
            let asked = params.get("protocolVersion").and_then(Value::as_str).unwrap_or_default();
            let version = PROTOCOL_VERSIONS.iter().find(|v| **v == asked).unwrap_or(&PROTOCOL_VERSIONS[0]);
            out.result(
                &id,
                json!({
                    "protocolVersion": version,
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "nux", "version": env!("CARGO_PKG_VERSION")},
                    "instructions": INSTRUCTIONS,
                }),
            );
        }
        "ping" => out.result(&id, json!({})),
        "tools/list" => out.result(&id, json!({"tools": tools()})),
        "tools/call" => {
            let (out, running, home) = (out.clone(), running.clone(), home.to_path_buf());
            std::thread::spawn(move || {
                let result = call_tool(&id, &params, &running, &home);
                let cancelled = running.lock().unwrap_or_else(|e| e.into_inner()).cancelled.remove(&key(&id));
                if !cancelled {
                    match result {
                        Ok(result) => out.result(&id, result),
                        Err(message) => out.error(&id, -32602, &message),
                    }
                }
            });
        }
        _ => out.error(&id, -32601, &format!("Method not found: {method}")),
    }
}

/// Where calls run unless they say otherwise: the project Claude Code was started in, else
/// the directory the server was started in.
fn project_dir() -> PathBuf {
    let cwd = std::env::current_dir().unwrap_or_else(|_| "/".into());
    std::env::var_os("CLAUDE_PROJECT_DIR").filter(|d| !d.is_empty()).map(PathBuf::from).filter(|d| d.is_dir()).unwrap_or(cwd)
}

/// A tool call: `Err` for a call that is not one (an unknown tool, a missing argument), a
/// result with `isError` for code that ran and failed.
fn call_tool(id: &Value, params: &Value, running: &Shared, home: &Path) -> Result<Value, String> {
    let name = params.get("name").and_then(Value::as_str).ok_or("tools/call needs a tool name")?;
    let arguments = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
    let text = |key: &str| arguments.get(key).and_then(Value::as_str).map(str::to_string);
    let (args, code, dir): (Vec<String>, String, PathBuf) = match name {
        "nux" => {
            let code = text("code").ok_or("The nux tool needs `code`: the Nushell code to run.")?;
            let mut args = Vec::new();
            if let Some(reason) = text("reason").filter(|r| !r.trim().is_empty()) {
                args.extend(["-r".to_string(), reason]);
            }
            let dir = match text("cwd").filter(|d| !d.is_empty()) {
                Some(dir) => {
                    let dir = home.join(expand_home(&dir));
                    if !dir.is_dir() {
                        return Ok(tool_result(format!("cwd: no such directory: {}", dir.display()), true));
                    }
                    dir
                }
                None => home.to_path_buf(),
            };
            // An empty `code` is run too: nux says what is wrong with it.
            (args, code, dir)
        }
        "nux_help" => {
            let mut args = Vec::new();
            match (text("command").filter(|c| !c.trim().is_empty()), text("find").filter(|f| !f.trim().is_empty())) {
                (Some(_), Some(_)) => return Ok(tool_result("Give `command` or `find`, not both.".into(), true)),
                (Some(command), None) => {
                    args.push("help".into());
                    args.extend(command.split_whitespace().map(str::to_string));
                }
                (None, Some(word)) => args.extend(["find".to_string(), word]),
                (None, None) => args.push("help".into()),
            }
            (args, String::new(), home.to_path_buf())
        }
        other => return Err(format!("Unknown tool: {other}")),
    };
    let (status, output) = run_child(id, &args, &code, &dir, running).map_err(|e| format!("nux could not start: {e}"))?;
    let failed = status != 0;
    let mut text = cap(output);
    if failed && text.trim().is_empty() {
        text = format!("nux exited with code {status}");
    }
    Ok(tool_result(text, failed))
}

fn tool_result(text: String, is_error: bool) -> Value {
    json!({"content": [{"type": "text", "text": text}], "isError": is_error})
}

fn expand_home(dir: &str) -> PathBuf {
    match dir.strip_prefix("~") {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => {
            let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| "/".into());
            home.join(rest.trim_start_matches('/'))
        }
        _ => PathBuf::from(dir),
    }
}

/// Run this binary with `args` and `code` on its stdin: its exit status and all it wrote.
fn run_child(id: &Value, args: &[String], code: &str, dir: &Path, running: &Shared) -> std::io::Result<(i32, String)> {
    let exe = std::env::current_exe()?;
    let (mut reader, writer) = std::io::pipe()?;
    let mut child: Child = {
        let mut command = Command::new(exe);
        command.args(args).current_dir(dir).env(VIA_ENV, VIA_MCP);
        command
            .stdin(Stdio::piped())
            .stdout(writer.try_clone()?)
            .stderr(writer);
        command.spawn()?
        // `command`, and with it this end of the pipe, is gone here: the pipe closes when the
        // child (and whatever it started) closes it.
    };
    running.lock().unwrap_or_else(|e| e.into_inner()).children.insert(key(id), child.id());

    let (done, output) = mpsc::channel();
    std::thread::spawn(move || {
        // All of the start and the end; `cap` makes a reply of them.
        let mut head = Vec::new();
        let mut tail: std::collections::VecDeque<u8> = std::collections::VecDeque::new();
        let mut dropped = 0usize;
        let mut chunk = [0u8; 8192];
        loop {
            match reader.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let into_head = n.min(REPLY_LIMIT - head.len());
                    head.extend_from_slice(&chunk[..into_head]);
                    tail.extend(&chunk[into_head..n]);
                    if tail.len() > REPLY_LIMIT {
                        let over = tail.len() - REPLY_LIMIT;
                        tail.drain(..over);
                        dropped += over;
                    }
                }
            }
        }
        let mut bytes = head;
        if dropped > 0 {
            bytes.extend_from_slice(format!("\n... {dropped} bytes left out ...\n").as_bytes());
        }
        bytes.extend(tail);
        let _ = done.send(bytes);
    });

    if let Some(mut stdin) = child.stdin.take() {
        // A child that fails before reading all of it closes the pipe: not an error here.
        let _ = stdin.write_all(code.as_bytes());
    }
    let status = child.wait();
    running.lock().unwrap_or_else(|e| e.into_inner()).children.remove(&key(id));
    let status = status?;
    let bytes = output.recv_timeout(DRAIN_AFTER_EXIT).unwrap_or_default();
    let code = status.code().unwrap_or_else(|| {
        use std::os::unix::process::ExitStatusExt;
        128 + status.signal().unwrap_or(0)
    });
    Ok((code, String::from_utf8_lossy(&bytes).into_owned()))
}

/// At most REPLY_LIMIT bytes: the start and the end, with a line saying how much is left out.
fn cap(text: String) -> String {
    if text.len() <= REPLY_LIMIT {
        return text;
    }
    let half = REPLY_LIMIT / 2;
    let mut start = half;
    while !text.is_char_boundary(start) {
        start -= 1;
    }
    let mut end = text.len() - half;
    while !text.is_char_boundary(end) {
        end += 1;
    }
    format!(
        "{}\n... {} bytes left out: too much for one reply. Save it to a file, or keep fewer lines ...\n{}",
        &text[..start],
        end - start,
        &text[end..]
    )
}

/// This nux is a call of `nux mcp`.
pub fn via_mcp() -> bool {
    std::env::var(VIA_ENV).is_ok_and(|via| via == VIA_MCP)
}

const RUN_SOMETHING: &str = "RUN SOMETHING
  The `nux` tool runs `code` as it is: no shell, nothing to quote or escape, several lines
  are fine. Give `reason`: why, in a few words. It runs in the project's directory, or in
  `cwd`. Below, `nux help <command>` is the `nux_help` tool with `command`, and
  `nux find <word>` is `nux_help` with `find`.
";

/// What the manual says about the command line, said for the tools instead.
const FOR_THE_TOOLS: &[(&str, &str)] = &[(
    "No time limit of its own: give your tool call more time for a long build or install.",
    "No time limit of its own: a call runs until it is done.",
)];

/// `nux help` for a caller of the tools: the manual's first section is about the command line.
pub fn help_text(text: &str) -> String {
    let (Some(start), Some(end)) = (text.find("RUN SOMETHING\n"), text.find("\nWRITE IT AS A SCRIPT")) else {
        return text.to_string();
    };
    let mut help = format!("{}{}{}", &text[..start], RUN_SOMETHING, &text[end..]);
    for (old, new) in FOR_THE_TOOLS {
        help = help.replace(old, new);
    }
    help
}

/// Ask a child to stop, as an agent's own time limit would: nux then ends what it started.
fn terminate(pid: u32) {
    unsafe {
        libc::kill(pid as libc::pid_t, libc::SIGTERM);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cap_keeps_start_and_end() {
        let text = format!("{}{}", "a".repeat(REPLY_LIMIT), "b".repeat(REPLY_LIMIT));
        let capped = cap(text);
        assert!(capped.len() < REPLY_LIMIT + 200);
        assert!(capped.starts_with('a') && capped.ends_with('b'));
        assert!(capped.contains("bytes left out"));
        assert_eq!(cap("short".into()), "short");
    }

    /// The manual for the tools: the command line's section replaced, nothing of it left.
    #[test]
    fn help_for_the_tools_speaks_of_the_tools() {
        let manual = include_str!("help.txt");
        let help = help_text(manual);
        assert!(help.contains("The `nux` tool runs `code` as it is"));
        assert!(help.contains("WRITE IT AS A SCRIPT"));
        for gone in ["<<'NU'", "nux <<<", "There is no -c", "call nux from"] {
            assert!(!help.contains(gone), "the manual for the tools still says {gone}");
        }
        for (old, _) in FOR_THE_TOOLS {
            assert!(manual.contains(old), "help.txt no longer says {old}: update FOR_THE_TOOLS");
        }
    }

    #[test]
    fn home_is_expanded_in_cwd() {
        assert!(expand_home("~/x").ends_with("x"));
        assert!(!expand_home("~/x").starts_with("~"));
        assert_eq!(expand_home("src"), PathBuf::from("src"));
        assert_eq!(expand_home("~other"), PathBuf::from("~other"));
    }
}
