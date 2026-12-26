//! The CLI: one command surface, one runtime.
//!
//! `limes run` is strictly one session. Several independent tasks are run by starting
//! several processes (or containers) — the host does not schedule a fleet, because
//! scheduling is either the agent's job (inside one task) or the operator's (outside).

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};

use crate::agent_host::Runtime;
use crate::sessions;
use crate::skills;
use crate::workspace;

pub fn component_path() -> PathBuf {
    std::env::var_os("LIMES_AGENT_COMPONENT")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(format!(
                "{}/../../build/components/limes-agent.component.wasm",
                env!("CARGO_MANIFEST_DIR")
            ))
        })
}

fn runtime(allow_subagents: bool) -> Result<Runtime> {
    Runtime::new(&component_path(), allow_subagents)
}

pub fn usage() -> &'static str {
    "usage: limes <command> [args]

  run [--session <id>] [--task-file <f>] [--allow-subagents] [--resume]
      [--ephemeral [--apply]] <task>               run one session (one task);
                                                   --resume with no task builds a factual
                                                   recovery briefing from the journal;
                                                   --resume <task> includes that briefing
                                                   and the new task (no automatic retry);
                                                   --ephemeral works in a copy and returns a
                                                   diff, --apply writes it back;
                                                   sub-agents are off unless allowed here
  sessions [--json]                                list sessions under $LIMES_HOME
  show <id>                                        a session's record and result
  journal <id> [--json] [--summary]                print the durable journal facts;
                                                   --summary is a derived read model
  watch [<id>] [--json]                            follow a session's timeline and live command output;
                                                    no service, no token, no browser
  say <id> <text> [--request-id KEY]               append one line to a session's human channel;
                                                   KEY makes a retry of the same message a no-op
  stop <id>                                        ask the running host to stop the command
                                                   in flight (SIGUSR1 to <session>/host.pid)
  ship <id> [file]                                 bundle a session for another node
  adopt <file>                                     unpack a session bundle here
  models                                           what the endpoint offers (context, price)
  prompt [--allow-subagents]                       the model-facing prompt
  version                                          driver and component versions
  doctor                                           what this process can do

  kernel prompt | kernel version | kernel step <turn> <ctx> <limit> <reply>
                                                   talk to the kernel test fixture

environment:
  LIMES_AGENT_COMPONENT  the component to load
  LIMES_HOME             root for sessions (default ~/.limes, %USERPROFILE%\\.limes on Windows)
  LIMES_WORKDIR          where commands run (default .)
  LIMES_MODEL, LIMES_API_BASE, LIMES_API_KEY
  LIMES_CTX_LIMIT, LIMES_MAX_TURNS, LIMES_PRICE_IN/OUT/CACHED, LIMES_MAX_COST
  LIMES_MOCK, LIMES_MOCK_USAGE
  LIMES_SKILLS           read-only skills to index for a run (default /skills)
  LIMES_SANDBOX          local|auto|opensandbox (default local)
  LIMES_LOCAL_SANDBOX    none|auto|bwrap local hardening (default none)
  LIMES_LOCAL_SANDBOX_NET share|isolate bwrap network namespace (default share)
  LIMES_BWRAP            the bubblewrap binary (default bwrap in PATH)

sub-agents: off for every run unless --allow-subagents is given. LIMES_SUBAGENTS is
deliberately ignored: an inherited environment must not start a second model loop.
"
}

pub async fn dispatch(args: Vec<String>) -> Result<()> {
    let mut args = args.into_iter();
    let Some(cmd) = args.next() else {
        print!("{}", usage());
        return Ok(());
    };
    let rest: Vec<String> = args.collect();
    match cmd.as_str() {
        "run" => run(&rest).await,
        "sessions" => list_sessions(&rest),
        "show" => show(&rest),
        "journal" => journal(&rest),
        "watch" => watch(&rest),
        "say" => say(&rest),
        "stop" => stop(&rest),
        "ship" => ship(&rest),
        "adopt" => adopt(&rest),
        "prompt" => {
            let allow = rest.iter().any(|a| a == "--allow-subagents");
            println!("{}", runtime(allow)?.prompt().await?);
            Ok(())
        }
        "version" => {
            println!("limes {}", env!("CARGO_PKG_VERSION"));
            let rt = runtime(false)?;
            println!("protocol {}", rt.version().await?);
            Ok(())
        }
        "doctor" => doctor().await,
        "models" => models(),
        "kernel" => crate::kernel_host::dispatch(&rest),
        "-h" | "--help" | "help" => {
            print!("{}", usage());
            Ok(())
        }
        other => Err(anyhow!("unknown command {other}\n\n{}", usage())),
    }
}

/// One task, one session. A second positional task is refused on purpose.
async fn run(args: &[String]) -> Result<()> {
    let mut session = None;
    let mut task_file = None;
    let mut allow_subagents = false;
    let mut resume = false;
    let mut ephemeral = false;
    let mut apply = false;
    let mut task_parts: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--session" => {
                let id = args
                    .get(i + 1)
                    .ok_or_else(|| anyhow!("--session needs an id"))?
                    .clone();
                // An empty value would name the sessions root itself, and a traversal would
                // leave it: both are refused here, before anything is created.
                sessions::validate_id(&id)?;
                session = Some(id);
                i += 2;
            }
            "--allow-subagents" => {
                allow_subagents = true;
                i += 1;
            }
            "--resume" => {
                resume = true;
                i += 1;
            }
            // The workspace is copied first and the copy is thrown away: the one part of
            // "irreversible actions" an approval prompt cannot fix (see docs/roadmap.md).
            "--ephemeral" => {
                ephemeral = true;
                i += 1;
            }
            // A person's flag, not the model's: copy the changes back into the real tree.
            "--apply" => {
                apply = true;
                i += 1;
            }
            "--task-file" => {
                task_file = Some(
                    args.get(i + 1)
                        .ok_or_else(|| anyhow!("--task-file needs a path"))?
                        .clone(),
                );
                i += 2;
            }
            flag if flag.starts_with("--") => return Err(anyhow!("unknown option {flag}")),
            _ => {
                task_parts.push(args[i].clone());
                i += 1;
            }
        }
    }

    if std::env::var_os("LIMES_EPHEMERAL").is_some_and(|v| !v.is_empty()) {
        ephemeral = true;
    }
    if apply && !ephemeral {
        return Err(anyhow!(
            "--apply needs --ephemeral: there is nothing to apply from when the session ran in the real tree"
        ));
    }
    if task_file.is_none() && task_parts.len() > 1 {
        return Err(anyhow!(
            "one process runs one session, but {} tasks were given.\n\nStart one process per task, e.g. `limes run \"a\" & limes run \"b\" &`, quote a task that contains spaces, or pass --task-file.",
            task_parts.len()
        ));
    }
    if resume && session.is_none() {
        return Err(anyhow!("--resume needs --session <id>"));
    }
    let id = session.unwrap_or_else(sessions::new_session_id);
    let task = match task_file {
        Some(path) => {
            fs::read_to_string(&path).with_context(|| format!("reading the task file {path}"))?
        }
        None => task_parts.join(" "),
    };
    let original_task = if resume {
        sessions::read_meta(&id)
            .ok()
            .and_then(|meta| {
                meta.get("task")
                    .and_then(|task| task.as_str())
                    .map(str::to_string)
            })
            .unwrap_or_default()
    } else {
        String::new()
    };
    let task = if resume && task.trim().is_empty() {
        // Bare `--resume`: the briefing itself is the task, as before.
        crate::journal::recovery_briefing(&sessions::session_dir(&id), &original_task)
            .map_err(|error| anyhow!("{error}"))?
    } else if resume {
        // `--resume <task>`: the factual briefing plus the new task. This is explicit only;
        // nothing in the host resumes a session on its own.
        crate::journal::recovery_briefing_with_task(
            &sessions::session_dir(&id),
            &original_task,
            &task,
        )
    } else {
        task
    };
    if task.trim().is_empty() {
        return Err(anyhow!(
            "run needs a task.\n\nOne process runs one session; for several tasks start several\nprocesses, e.g. `limes run \"a\" & limes run \"b\" &`."
        ));
    }
    // Skills are read once, before the loop starts. The index is data the model may read —
    // it is never put into the prompt — and no failure here may stop the session.
    match skills::generate_index(&sessions::session_dir(&id)) {
        Ok(0) => {}
        Ok(n) => {
            if std::env::var_os("LIMES_QUIET").is_none_or(|v| v.is_empty()) {
                eprintln!("limes: {n} skill(s) indexed");
            }
        }
        Err(reason) => eprintln!("limes: skills: {reason} (continuing without a skill index)"),
    }
    // Copy the tree in before the runtime reads LIMES_WORKDIR, then point the session at the
    // copy. Nothing else knows: the guest, the prompt and the commands all see a directory.
    let copy = if ephemeral {
        let source = std::env::var("LIMES_WORKDIR").unwrap_or_else(|_| ".".to_string());
        let ws = match workspace::prepare(&id, Path::new(&source)) {
            Ok(ws) => {
                let (files, bytes) = ws.size();
                if std::env::var_os("LIMES_QUIET").is_none_or(|v| v.is_empty()) {
                    eprintln!(
                        "limes: ephemeral workspace: {files} file(s), {bytes} bytes copied from {}",
                        ws.source.display()
                    );
                }
                std::env::set_var("LIMES_WORKDIR", &ws.workdir);
                Some(ws)
            }
            // No copy means the run would edit the real tree: refuse rather than guess.
            Err(reason) => return Err(anyhow!("{reason}")),
        };
        ws
    } else {
        None
    };

    let summary = runtime(allow_subagents)?.run(task, id.clone()).await?;
    println!("{summary}");

    if let Some(ws) = copy {
        let diff = ws.diff()?;
        ws.write_diff(&diff)?;
        let (added, removed, modified) = diff.counts();
        eprintln!(
            "limes: workspace: {added} added, {removed} removed, {modified} modified (diff at {})",
            ws.diff_path.display()
        );
        if !diff.is_empty() {
            eprint!("{}", diff.summary());
        }
        if apply {
            ws.apply(&diff)?;
            eprintln!(
                "limes: workspace: changes applied to {}",
                ws.source.display()
            );
        } else if !diff.is_empty() {
            eprintln!(
                "limes: the original tree is untouched; review {} then re-run with --apply, or apply it yourself",
                ws.diff_path.display()
            );
        }
    }
    Ok(())
}

/// What this endpoint offers, and whether the configured model is among it.
fn models() -> Result<()> {
    let client = crate::llm::Client::from_env().map_err(|e| anyhow!("{e}"))?;
    let listed = crate::llm::list_models(&client.base, &client.key, client.style)
        .map_err(|e| anyhow!("listing models at {}: {e}", client.base))?;
    println!(
        "{}  ({} style, {} models)",
        client.base,
        client.style.as_str(),
        listed.len()
    );
    for m in &listed {
        let context = m
            .context
            .map(|c| format!("{c:>9}"))
            .unwrap_or_else(|| "        ?".to_string());
        let price = match (m.price_in, m.price_out) {
            (Some(i), Some(o)) => format!("${i:.2}/${o:.2} per 1M"),
            _ => "-".to_string(),
        };
        let marker = if m.id == client.model { "*" } else { " " };
        println!("{marker} {context}  {:<52} {price}", m.id);
    }
    if !listed.iter().any(|m| m.id == client.model) {
        println!(
            "\nwarning: LIMES_MODEL={} is not listed by this endpoint",
            client.model
        );
    }
    Ok(())
}

/// Print the host-owned durable journal facts. This is read-only; it never decides.
///
/// `--json` prints the raw events and the default listing is unchanged; `--summary` prints the
/// derived read model and wins when both flags are given.
fn journal(args: &[String]) -> Result<()> {
    let id = args
        .iter()
        .find(|arg| !arg.starts_with("--"))
        .ok_or_else(|| anyhow!("journal needs a session id"))?;
    let dir = sessions::session_dir_checked(id)?;
    if args.iter().any(|arg| arg == "--summary") {
        println!(
            "{}",
            crate::journal::summary(&dir).map_err(|error| anyhow!("{error}"))?
        );
        return Ok(());
    }
    let events = crate::journal::read(&dir);
    if args.iter().any(|arg| arg == "--json") {
        println!("{}", serde_json::to_string_pretty(&events)?);
    } else if events.is_empty() {
        println!("no journal events for {id}");
    } else {
        for event in events {
            let kind = event
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("event");
            let seq = event.get("seq").and_then(|v| v.as_u64()).unwrap_or(0);
            let call = event
                .get("data")
                .and_then(|data| data.get("call_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let status = event
                .get("data")
                .and_then(|data| data.get("status"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if call.is_empty() && status.is_empty() {
                println!("{seq:>6}  {kind}");
            } else if status.is_empty() {
                println!("{seq:>6}  {kind}  {call}");
            } else {
                println!("{seq:>6}  {kind}  {call}  {status}");
            }
        }
    }
    Ok(())
}

fn list_sessions(args: &[String]) -> Result<()> {
    let sessions = sessions::list()?;
    if args.iter().any(|a| a == "--json") {
        let rows: Vec<serde_json::Value> = sessions
            .iter()
            .map(|s| {
                serde_json::json!({
                    "session": s.id,
                    "status": s.status,
                    "turns": s.turns,
                    "cost_usd": s.cost_usd,
                    "task": s.task,
                })
            })
            .collect();
        println!("{}", serde_json::to_string_pretty(&rows)?);
        return Ok(());
    }
    if sessions.is_empty() {
        println!("no sessions under {}", sessions::sessions_root().display());
        return Ok(());
    }
    for s in sessions {
        let task: String = s.task.chars().take(60).collect();
        println!(
            "{}\t{}\t{} turns\t${:.4}\t{}",
            s.id, s.status, s.turns, s.cost_usd, task
        );
    }
    Ok(())
}

fn show(args: &[String]) -> Result<()> {
    let id = args
        .first()
        .ok_or_else(|| anyhow!("show needs a session id"))?;
    let dir = sessions::session_dir_checked(id)?;
    let meta = sessions::read_meta(id)?;
    println!("{}", render_meta(&meta)?);
    let result = dir.join("log/result.json");
    if let Ok(text) = fs::read_to_string(&result) {
        println!("\nresult:\n{text}");
    }
    Ok(())
}

/// `limes watch [<id>|--json]` — follow a session's timeline in the terminal.
///
/// The terminal view of a session: it needs no service, no token and no browser, so it works
/// over SSH on a machine where only files and `limes` exist. It prints the existing timeline,
/// then polls for new rows and stops when the session has finished and there is nothing left
/// to print — so it also composes: `limes watch x | grep '^\$ '`.
///
/// While a command runs, the host appends its raw output to `<session>/log/live-command.txt`;
/// `watch` tails that file too, so a person sees output before the command ends. Text mode
/// prints the new bytes raw; `--json` prints one object per read, `{"kind":"live","detail":…}`,
/// beside the timeline rows. The finished command's timeline row still repeats the output.
fn watch(args: &[String]) -> Result<()> {
    let json = args.iter().any(|a| a == "--json");
    let id = args.iter().find(|a| !a.starts_with('-')).cloned();
    let id = match id {
        Some(id) => {
            sessions::validate_id(&id)?;
            id
        }
        // No id: the newest session, which is what "watch" usually means at a prompt.
        None => sessions::list()?
            .into_iter()
            .next()
            .map(|s| s.id)
            .ok_or_else(|| anyhow!("no sessions under {}", sessions::sessions_root().display()))?,
    };
    let dir = sessions::session_dir(&id);
    let session = limes_session::Session::open(&dir)?;
    let mut live = LiveTail::new(dir.join("log/live-command.txt"));
    // The timeline is rebuilt on every read from transcript + exec + ledger, so a row
    // appended to an earlier source (for example the guest's turn status in the transcript)
    // shifts the `seq` of every row after it. A cursor on `seq` can therefore miss or repeat
    // rows while a session is live. Track the rows already printed by (kind, detail) and
    // print the suffix that changed; an insertion in the middle may repeat the rows that
    // moved, but no row is lost.
    let mut printed: Vec<(String, String)> = Vec::new();
    // Printable rows first, so a person who attaches late still sees the story.
    let mut quiet_since_finish = 0usize;
    loop {
        let events = session.timeline(None);
        let rows: Vec<(String, String)> = events
            .iter()
            .map(|event| {
                (
                    format!("{:?}", event.kind).to_lowercase(),
                    event.detail.clone(),
                )
            })
            .collect();
        let mut prefix = 0usize;
        while prefix < printed.len() && prefix < rows.len() && printed[prefix] == rows[prefix] {
            prefix += 1;
        }
        for (event, (kind, _)) in events.iter().zip(rows.iter()).skip(prefix) {
            if json {
                println!(
                    "{}",
                    serde_json::json!({
                        "seq": event.seq,
                        "kind": kind,
                        "detail": event.detail,
                        "at": event.at,
                    })
                );
            } else {
                println!("{}", event.detail);
            }
        }
        printed = rows;
        // New bytes from the command in flight, if the host is publishing a live log. Text
        // mode prints them raw; --json tags them `kind: "live"` so a consumer can tell live
        // output from a timeline row.
        if let Some(bytes) = live.read_new() {
            if json {
                let text = String::from_utf8_lossy(&bytes).into_owned();
                println!("{}", serde_json::json!({ "kind": "live", "detail": text }));
            } else {
                let mut stdout = std::io::stdout().lock();
                let _ = stdout.write_all(&bytes);
                let _ = stdout.flush();
            }
        }
        let _ = std::io::stdout().flush();
        // Done means: the session is not running and two consecutive polls brought nothing.
        // One quiet poll is not enough — the host writes meta before its last event, or the
        // other way round, and exiting early would truncate the tail.
        if !session.is_running() {
            quiet_since_finish += 1;
            if quiet_since_finish >= 2 {
                return Ok(());
            }
        } else {
            quiet_since_finish = 0;
        }
        std::thread::sleep(std::time::Duration::from_millis(300));
    }
}

/// Follows `<session>/log/live-command.txt` for `limes watch`.
///
/// The host keeps that file only while a watched command runs: it is truncated at command
/// start with `$ <shell>` and the raw output as it arrives, and removed when the command ends.
/// The tail remembers how far it has read. A missing file resets the offset (the command ended
/// or has not started); a file shorter than the offset was truncated for a new command, so it
/// resets too. On Unix a replaced file (a new inode, e.g. the host removed and recreated it
/// between two polls) also resets, so a tail can never skip the start of a longer new command.
/// Reads are best effort: a file that cannot be read is simply skipped.
struct LiveTail {
    path: PathBuf,
    offset: u64,
    #[cfg(unix)]
    identity: Option<(u64, u64)>,
}

impl LiveTail {
    fn new(path: PathBuf) -> Self {
        Self {
            path,
            offset: 0,
            #[cfg(unix)]
            identity: None,
        }
    }

    /// Bytes appended since the last call, or `None` when there is nothing new.
    fn read_new(&mut self) -> Option<Vec<u8>> {
        use std::io::{Read, Seek, SeekFrom};
        let meta = match fs::metadata(&self.path) {
            Ok(meta) => meta,
            Err(_) => {
                // Missing: the command ended (the host removes the file) or has not started.
                self.offset = 0;
                #[cfg(unix)]
                {
                    self.identity = None;
                }
                return None;
            }
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let identity = (meta.dev(), meta.ino());
            if let Some(seen) = self.identity {
                if seen != identity {
                    // A new file at the same path: a new command started, read it from the top.
                    self.offset = 0;
                }
            }
            self.identity = Some(identity);
        }
        let len = meta.len();
        if len < self.offset {
            // Truncated in place: a new command started. Begin again at the top.
            self.offset = 0;
        }
        if len == self.offset {
            return None;
        }
        let mut file = fs::File::open(&self.path).ok()?;
        if self.offset > 0 {
            file.seek(SeekFrom::Start(self.offset)).ok()?;
        }
        let mut buf = Vec::new();
        file.read_to_end(&mut buf).ok()?;
        if buf.is_empty() {
            return None;
        }
        self.offset += buf.len() as u64;
        Some(buf)
    }
}

/// `limes say <id> <text> [--request-id KEY]` — append one line to a session's human channel.
///
/// The path comes from the same function the console API uses (`limes_session::human_inbox_for`),
/// so a line written here lands where the running host reads it — including for a session the
/// console started, whose channel is `<home>/human/<id>/`.
///
/// With `--request-id KEY`, a key already recorded in the session's `requests.jsonl` sidecar
/// makes the call a no-op (exit 0, nothing appended): a retried send is safe. A new key writes
/// the inbox line first, then records the key; a sidecar write failure is a loud error because
/// the message was already sent and a retry may duplicate it (at-least-once).
fn say(args: &[String]) -> Result<()> {
    let (id, text, request_id) = split_say_args(args)?;
    sessions::validate_id(&id)?;
    let home = sessions::home();
    if let Some(key) = &request_id {
        if limes_session::session::human_request_recorded(&home, &id, key) {
            println!("already recorded for {id} (request_id {key}); nothing appended");
            return Ok(());
        }
    }
    limes_session::send_human(&home, &id, &text)
        .with_context(|| format!("could not write the human channel of {id}"))?;
    if let Some(key) = &request_id {
        limes_session::session::record_human_request(&home, &id, key).map_err(|err| {
            anyhow!(
                "the message to {id} was sent, but request_id {key} was not recorded in requests.jsonl: {err}; a retry may deliver it again"
            )
        })?;
    }
    println!(
        "sent to {id} ({})",
        limes_session::human_inbox_for(&home, &id).display()
    );
    Ok(())
}

/// `limes stop <id>` — ask the running host to stop the command in flight.
///
/// The host publishes its pid in `<session>/host.pid`; this sends it SIGUSR1. There is no
/// stop *file* any more: a model's command runs with the same uid and can write anywhere in
/// the session directory, so a writable `stop` file let it forge the person's brake (exit 130
/// plus `[stopped by the human]`). A command cannot send this signal — it runs in its own PID
/// namespace and cannot see this process — and writing a file named `stop` now does nothing.
fn stop(args: &[String]) -> Result<()> {
    let id = args
        .first()
        .ok_or_else(|| anyhow!("stop needs a session id"))?;
    sessions::validate_id(id)?;
    let dir = sessions::session_dir_checked(id)?;
    let pid = session_host_pid(&dir)?;
    signal_host(pid).with_context(|| format!("could not signal the host of {id} (pid {pid})"))?;
    println!("asked {id} to stop its command (SIGUSR1 -> host pid {pid})");
    Ok(())
}

/// Read the pid the session's host published, refusing a file that is not a live limes.
fn session_host_pid(dir: &Path) -> Result<i32> {
    let path = dir.join(crate::agent_host::HOST_PID_FILE);
    let text = fs::read_to_string(&path).with_context(|| {
        format!(
            "no running host for this session ({} is missing; only `limes run` publishes it)",
            path.display()
        )
    })?;
    let pid: i32 = text.trim().parse().with_context(|| {
        format!(
            "{} does not name a process id: {:?}",
            path.display(),
            text.trim()
        )
    })?;
    if pid <= 0 {
        return Err(anyhow!("{} names an invalid pid {pid}", path.display()));
    }
    if !host_still_runs(pid) {
        return Err(anyhow!(
            "{} names pid {pid}, which is not a running limes host; the file is stale",
            path.display()
        ));
    }
    Ok(pid)
}

/// Is `pid` still the limes process that published it?
///
/// `kill(pid, 0)` alone is not enough: a crashed run leaves `host.pid` behind and the kernel
/// reuses pids, so signalling a number without asking who holds it could stop an unrelated
/// process. `/proc/<pid>/cmdline` is the cheapest proof available and needs no privilege.
#[cfg(unix)]
fn host_still_runs(pid: i32) -> bool {
    // SAFETY: signal 0 has no effect beyond asking the kernel whether the pid exists.
    if unsafe { libc::kill(pid, 0) } != 0 {
        return false;
    }
    let Ok(raw) = fs::read(format!("/proc/{pid}/cmdline")) else {
        // No procfs: the liveness check above is all that is available.
        return true;
    };
    let argv0 = raw.split(|b| *b == 0).next().unwrap_or(&[]);
    let argv0 = String::from_utf8_lossy(argv0);
    Path::new(argv0.as_ref())
        .file_name()
        .map(|name| name.to_string_lossy().contains("limes"))
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn host_still_runs(_pid: i32) -> bool {
    // The signal path does not exist here; let `signal_host` report it.
    true
}

/// Send SIGUSR1 to the host: its listener counts the request and stops the group in flight.
fn signal_host(pid: i32) -> Result<()> {
    #[cfg(unix)]
    {
        // SAFETY: `kill` with a signal number has no memory-safety preconditions; `pid` was
        // read from the session's pid file and checked against `/proc`.
        let rc = unsafe { libc::kill(pid, libc::SIGUSR1) };
        if rc == 0 {
            Ok(())
        } else {
            Err(std::io::Error::last_os_error().into())
        }
    }
    #[cfg(not(unix))]
    {
        let _ = pid;
        Err(anyhow!(
            "this platform has no SIGUSR1, so `limes stop` is not available"
        ))
    }
}

/// Split `say`'s arguments: `<id> <text...>`, with an optional `--request-id KEY` or
/// `--request-id=KEY` in any position. The key is opaque and stored verbatim; only "blank
/// after trim" and "more than 128 UTF-8 bytes" are refused, the same rule as the console API.
fn split_say_args(args: &[String]) -> Result<(String, String, Option<String>)> {
    let mut positional: Vec<String> = Vec::new();
    let mut request_id: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--request-id" {
            let value = args.get(i + 1).ok_or_else(|| {
                anyhow!("--request-id needs a value: `limes say <id> \"...\" --request-id KEY`")
            })?;
            if request_id.is_some() {
                return Err(anyhow!("--request-id was given more than once"));
            }
            request_id = Some(value.clone());
            i += 2;
            continue;
        }
        if let Some(value) = arg.strip_prefix("--request-id=") {
            if request_id.is_some() {
                return Err(anyhow!("--request-id was given more than once"));
            }
            request_id = Some(value.to_string());
            i += 1;
            continue;
        }
        positional.push(arg.clone());
        i += 1;
    }
    let id = positional
        .first()
        .ok_or_else(|| anyhow!("say needs a session id and a message"))?
        .clone();
    let text = positional[1..].join(" ");
    if text.trim().is_empty() {
        return Err(anyhow!(
            "say needs a message after the id: `limes say <id> \"...\"`"
        ));
    }
    if let Some(key) = &request_id {
        if key.trim().is_empty() {
            return Err(anyhow!("request_id must not be blank when present"));
        }
        if key.len() > 128 {
            return Err(anyhow!(
                "request_id must be at most 128 bytes (got {})",
                key.len()
            ));
        }
    }
    Ok((id, text, request_id))
}

/// `meta.json` keeps times as `epoch:<seconds>` so the format has no timezone assumptions.
/// A person reading `show` should not have to decode that, so it is rendered here and the
/// stored value is left alone.
fn render_meta(meta: &serde_json::Value) -> Result<String> {
    let mut shown = meta.clone();
    for key in ["started", "finished"] {
        let Some(text) = shown.get(key).and_then(|v| v.as_str()) else {
            continue;
        };
        if let Some(seconds) = text
            .strip_prefix("epoch:")
            .and_then(|s| s.parse::<u64>().ok())
        {
            shown[key] = serde_json::json!(human_time(seconds));
        }
    }
    Ok(serde_json::to_string_pretty(&shown)?)
}

/// Seconds since the epoch as a UTC timestamp, without pulling in a date library.
fn human_time(seconds: u64) -> String {
    let (days, rem) = (seconds / 86_400, seconds % 86_400);
    let (h, m, s) = (rem / 3_600, (rem % 3_600) / 60, rem % 60);
    // civil-from-days (Howard Hinnant's algorithm), shifted to the Unix epoch
    let z = days as i64 + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { y + 1 } else { y };
    format!("{year:04}-{month:02}-{d:02}T{h:02}:{m:02}:{s:02}Z")
}

fn ship(args: &[String]) -> Result<()> {
    let id = args
        .first()
        .ok_or_else(|| anyhow!("ship needs a session id"))?;
    let dir = sessions::session_dir_checked(id)?;
    if !dir.is_dir() {
        return Err(anyhow!("no session {id} at {}", dir.display()));
    }
    let out = match args.get(1) {
        Some(path) => PathBuf::from(path),
        None => PathBuf::from(format!("{id}.limespack")),
    };

    // A bundle is the session directory plus a manifest of what it contains, so the other
    // node can refuse a truncated or mismatched transfer.
    let mut files = Vec::new();
    collect(&dir, &dir, &mut files)?;
    let mut manifest = String::from("{\"session\":");
    manifest.push_str(&serde_json::to_string(id)?);
    manifest.push_str(",\"files\":{");
    for (i, (rel, _)) in files.iter().enumerate() {
        if i > 0 {
            manifest.push(',');
        }
        manifest.push_str(&serde_json::to_string(rel)?);
        manifest.push(':');
        manifest.push_str(&serde_json::to_string(&sha256_file(&dir.join(rel))?)?);
    }
    manifest.push_str("}}");

    let file = fs::File::create(&out)?;
    let enc = flate2::write::GzEncoder::new(file, flate2::Compression::default());
    let mut tar = tar::Builder::new(enc);
    let mut header = tar::Header::new_gnu();
    header.set_size(manifest.len() as u64);
    header.set_mode(0o644);
    header.set_cksum();
    tar.append_data(&mut header, "manifest.json", manifest.as_bytes())?;
    for (rel, abs) in &files {
        tar.append_path_with_name(abs, rel)?;
    }
    tar.into_inner()?.finish()?;
    println!(
        "shipped {id} -> {} ({} files, {} bytes)",
        out.display(),
        files.len(),
        fs::metadata(&out).map(|m| m.len()).unwrap_or(0)
    );
    Ok(())
}

fn adopt(args: &[String]) -> Result<()> {
    let bundle = args
        .first()
        .ok_or_else(|| anyhow!("adopt needs a bundle path"))?;
    let file = fs::File::open(bundle).with_context(|| format!("opening {bundle}"))?;
    let mut ar = tar::Archive::new(flate2::read::GzDecoder::new(file));
    let staging = sessions::sessions_root().join(format!(".adopt-{}", std::process::id()));
    let _ = fs::remove_dir_all(&staging);
    fs::create_dir_all(&staging)?;
    ar.unpack(&staging)?;

    let manifest_path = staging.join("manifest.json");
    let manifest: serde_json::Value = serde_json::from_str(
        &fs::read_to_string(&manifest_path).with_context(|| "the bundle has no manifest.json")?,
    )?;
    let id = manifest["session"]
        .as_str()
        .ok_or_else(|| anyhow!("the manifest has no session id"))?
        .to_string();

    // Verify every file against the manifest before it can land.
    if let Some(files) = manifest["files"].as_object() {
        for (rel, expected) in files {
            let actual = sha256_file(&staging.join(rel))?;
            if Some(actual.as_str()) != expected.as_str() {
                let _ = fs::remove_dir_all(&staging);
                return Err(anyhow!("bundle corrupted: {rel} does not match its hash"));
            }
        }
    }
    fs::remove_file(&manifest_path).ok();

    // The id came out of the bundle's own manifest, i.e. from another machine. Validate it
    // and then prove the join stayed inside the sessions root, because the next lines delete
    // whatever is there before moving the bundle in.
    sessions::validate_id(&id)?;
    let dest = sessions::session_dir(&id);
    let root = sessions::sessions_root();
    let canonical_root = root.canonicalize().unwrap_or_else(|_| root.clone());
    let parent = dest.parent().unwrap_or(&root).to_path_buf();
    let canonical_parent = parent.canonicalize().unwrap_or_else(|_| parent.clone());
    if !canonical_parent.starts_with(&canonical_root) {
        let _ = fs::remove_dir_all(&staging);
        return Err(anyhow!(
            "the bundle names a session outside {}: {id:?}",
            root.display()
        ));
    }
    if dest.exists() {
        fs::remove_dir_all(&dest)?;
    }
    fs::create_dir_all(dest.parent().unwrap())?;
    fs::rename(&staging, &dest)?;
    println!("adopted {id}");
    Ok(())
}

fn collect(root: &Path, dir: &Path, out: &mut Vec<(String, PathBuf)>) -> Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if path.file_name().map(|n| n == ".lock").unwrap_or(false) {
            continue;
        }
        if path.is_dir() {
            collect(root, &path, out)?;
        } else {
            let rel = path.strip_prefix(root)?.to_string_lossy().to_string();
            out.push((rel, path));
        }
    }
    Ok(())
}

fn sha256_file(path: &Path) -> Result<String> {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    let mut f = fs::File::open(path)?;
    std::io::copy(&mut f, &mut hasher)?;
    Ok(format!("{:x}", hasher.finalize()))
}

async fn doctor() -> Result<()> {
    let component = component_path();
    println!("component: {}", component.display());
    if let Ok(bytes) = fs::read(&component) {
        println!(
            "  sha256:  {}",
            crate::agent_host::component_sha256(&component)?
        );
        println!("  bytes:   {}", bytes.len());
        match std::env::var("LIMES_AGENT_SHA256") {
            Ok(pinned) if !pinned.trim().is_empty() => {
                let actual = crate::agent_host::component_sha256(&component)?;
                let matches = actual.eq_ignore_ascii_case(pinned.trim());
                println!(
                    "  pinned:  {} ({})",
                    pinned.trim(),
                    if matches {
                        "matches"
                    } else {
                        "MISMATCH: a run will refuse to start"
                    }
                );
            }
            _ => println!("  pinned:  (none; set LIMES_AGENT_SHA256 to enforce)"),
        }
    } else {
        println!("  (missing)");
    }
    println!("sessions:  {}", sessions::sessions_root().display());
    println!(
        "processes: {} reaping ({})",
        crate::reaper::mode(),
        crate::reaper::child_count()
    );
    println!("commands:  {}", crate::agent_host::command_isolation());
    println!("local-sandbox: {}", crate::bwrap::doctor_line());
    println!(
        "sandbox:   {}",
        crate::agent_host::sandbox_doctor_line().await
    );
    println!("sub-agents: off (default; enable a run with --allow-subagents)");
    if crate::agent_host::stale_subagents_env() {
        println!("  warning:  LIMES_SUBAGENTS is set but ignored; use the --allow-subagents flag");
    }
    println!(
        "workdir:   {}",
        std::env::var("LIMES_WORKDIR").unwrap_or_else(|_| ".".into())
    );
    let rt = runtime(false)?;
    let harnesses = rt.harness_names();
    println!(
        "harnesses: {} (default: {})",
        harnesses.join(", "),
        rt.default_harness()
    );
    println!("protocol:  {}", rt.version().await?);
    if let Ok(client) = crate::llm::Client::from_env() {
        println!(
            "model:     {} via {} ({})",
            client.model,
            client.style.as_str(),
            client.base
        );
        if client.keyless {
            println!("credential: no key here (credential gateway)");
        } else {
            // Be specific about what this mode means: the model's own commands run as the
            // same uid, so they can read this process's environment — inherited, and via
            // /proc/<pid>/environ. Clearing the child's environment would not help.
            println!("credential: key in this process");
            println!(
                "           warning: the model's commands run as the same uid and can read \
                 this environment (inherited, and /proc/<pid>/environ)."
            );
            println!(
                "           for anything but development, use the credential gateway \
                 (deploy/compose.yaml or deploy/container/run.sh)."
            );
        }
        println!("context:   {} tokens", crate::llm::resolve_context_limit());
    } else {
        println!("model:     (no LIMES_API_KEY and no gateway; mock runs only)");
    }
    let _ = std::io::stdout().flush();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("limes-cli-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn a_session_without_a_pid_file_has_no_running_host() {
        let dir = tmp("stop-missing");
        let message = session_host_pid(&dir).unwrap_err().to_string();
        assert!(message.contains("no running host"), "{message}");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_pid_file_naming_this_limes_process_is_accepted() {
        let dir = tmp("stop-live");
        let pid = std::process::id() as i32;
        fs::write(
            dir.join(crate::agent_host::HOST_PID_FILE),
            format!("{pid}\n"),
        )
        .unwrap();
        assert_eq!(session_host_pid(&dir).unwrap(), pid);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_pid_file_that_is_not_a_pid_is_refused() {
        let dir = tmp("stop-garbage");
        fs::write(dir.join(crate::agent_host::HOST_PID_FILE), "not-a-pid\n").unwrap();
        assert!(session_host_pid(&dir).is_err());
        let _ = fs::remove_dir_all(dir);
    }
}
