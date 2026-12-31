//! The lightweight local sandbox: one `bubblewrap` (`bwrap`) invocation per command.
//!
//! `LIMES_SANDBOX=local` runs the model's `bash -lc` in this process's world unless something
//! narrows it. The default wrapper (`agent_host::shell_prefix`) only puts the command in a
//! user+PID namespace: process visibility is closed, the filesystem and the network are still
//! shared with `limes` and with the credential gateway. This module is the optional hardening
//! step for the same local backend: `bwrap` gives the command a **fresh root** made of a
//! read-only system tree plus a few explicitly bound session paths, an optional network
//! namespace, and the same process group the host already manages.
//!
//! The evaluation that chose bwrap over nsjail (a process-per-command sandbox, a ~100 KB
//! package, no daemon) and the measurements behind the +10 ms/command estimate are in
//! the local-sandbox design notes (out of tree). What this mode is **not**:
//! a replacement for a remote sandbox provider. It shares the kernel, has no cgroup limits
//! and no seccomp policy; see `docs/limitations.md`.
//!
//! # What a command can see
//!
//! * read-only identity binds for the minimal root: `/usr`, `/bin`, `/lib`, `/lib64`, `/etc`
//!   (and `/usr/local`, `/opt`, `/sbin` when the machine has them);
//! * `/dev`, a fresh `/proc`, and a `tmpfs` on `/tmp` (`HOME` and `TMPDIR` point there);
//! * the session workdir, read-write, at its own absolute path;
//! * the session's `memory/` read-write, `log/tasks/` read-write when it exists, and
//!   `skills/` read-only when it exists — **all at their real absolute paths**, so
//!   `$LIMES_TRANSCRIPT` and `$LIMES_SESSION_DIR/...` keep working unchanged;
//! * the skills catalog and the MCP catalog directory read-only when they exist.
//!
//! Everything else in the session root (`meta.json`, `exec.jsonl`, `host.pid`, the human
//! inbox) is not mounted at all: it is not hidden by a permission bit a command could talk
//! its way around, it simply does not exist in that mount namespace. The CLI convenience
//! `LIMES_HOME=$work/.limes` puts the home (and session root) inside the bound workdir; a
//! fresh tmpfs is mounted over the nested home right after the workdir bind, so the home and
//! session records stay hidden while `memory/`, `log/tasks/`, `skills/` and catalogs are
//! bound back inside. When `LIMES_HOME` *is* the workdir, the workdir itself cannot be
//! hidden, so only the `sessions/` root is hidden (other home files are workdir content and
//! stay visible). Model-chosen task workdirs are constrained inside the session workdir and
//! cannot bind the session root or another host directory.
//!
//! # Modes
//!
//! * `LIMES_LOCAL_SANDBOX=none` (default) — the previous behaviour, byte for byte: the
//!   legacy `unshare -U -p` wrapper when this host allows it, a bare command otherwise.
//! * `LIMES_LOCAL_SANDBOX=auto` — bwrap when the probes pass, the legacy wrapper otherwise.
//!   A degradation is reported by `limes doctor`, never silent.
//! * `LIMES_LOCAL_SANDBOX=bwrap` — bwrap or a **startup error**: a run that believes it is
//!   isolated while it is not is worse than a run that refuses to start.
//! * `LIMES_LOCAL_SANDBOX_NET=share` (default) keeps this network namespace, so egress works
//!   and the gateway is reachable exactly as before; `isolate` adds `--unshare-net` (only
//!   `lo` remains: no provider, no gateway, no egress).
//! * `LIMES_BWRAP` names the binary (default: `bwrap` from `PATH`).
//!
//! PID namespaces are used only when the probe says this host allows one. They are the one
//! feature that cannot be relied on inside another container (nested `--unshare-pid --proc`
//! is often refused by the outer seccomp/AppArmor profile); without them the mount and,
//! when requested, network isolation still apply.

use std::ffi::OsString;
use std::path::{Component, Path, PathBuf};
use std::sync::OnceLock;

use anyhow::{anyhow, bail, Result};

/// The mode selector: `none`, `auto` or `bwrap`.
pub const MODE_ENV: &str = "LIMES_LOCAL_SANDBOX";
/// The network selector for bwrap: `share` or `isolate`.
pub const NET_ENV: &str = "LIMES_LOCAL_SANDBOX_NET";
/// The binary selector for bwrap.
pub const BINARY_ENV: &str = "LIMES_BWRAP";

/// Where the sandbox puts `HOME` and `TMPDIR` (a fresh tmpfs).
const SANDBOX_TMP: &str = "/tmp";

/// The `PATH` a sandboxed command gets: the system directories the minimal root exposes.
///
/// Inheriting the host's `PATH` would advertise directories that do not exist in the fresh
/// root (`$HOME/.cargo/bin`, a toolchain under `/opt/...`); a deterministic list is honest.
const SANDBOX_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

/// Read-only identity binds that make a usable root, in order. Missing entries are skipped.
const MINIMAL_ROOT: &[&str] = &[
    "/usr",
    "/bin",
    "/lib",
    "/lib64",
    "/etc",
    "/usr/local",
    "/opt",
    "/sbin",
];

/// Session subdirectories a command may see, relative to the session directory.
const MEMORY_DIR: &str = "memory";
const LOG_TASKS_DIR: &str = "log/tasks";
const SESSION_SKILLS_DIR: &str = "skills";

/// `LIMES_LOCAL_SANDBOX`: how much local hardening to ask for.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Mode {
    /// No bwrap: the legacy `unshare -U -p` wrapper when available. The default, because a
    /// changed default is a changed security story for every existing run.
    #[default]
    None,
    /// bwrap when it works here, legacy wrapper otherwise; `limes doctor` says which.
    Auto,
    /// bwrap or a startup error.
    Bwrap,
}

impl Mode {
    /// Parse one `LIMES_LOCAL_SANDBOX` value; empty means the default.
    pub fn parse(raw: &str) -> Result<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "none" | "off" | "0" => Ok(Self::None),
            "auto" => Ok(Self::Auto),
            "bwrap" => Ok(Self::Bwrap),
            other => Err(anyhow!(
                "unknown LIMES_LOCAL_SANDBOX={other:?}; use \"none\", \"auto\" or \"bwrap\""
            )),
        }
    }

    /// Read the mode from the environment.
    pub fn from_env() -> Result<Self> {
        Self::parse(&std::env::var(MODE_ENV).unwrap_or_default())
    }

    /// The canonical spelling, for `limes doctor` and messages.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Auto => "auto",
            Self::Bwrap => "bwrap",
        }
    }
}

/// `LIMES_LOCAL_SANDBOX_NET`: whether a bwrap command keeps the network namespace.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Net {
    /// Keep this network namespace: egress and the gateway are reachable, as before.
    #[default]
    Share,
    /// `--unshare-net`: only loopback. Egress is gone and so is the gateway.
    Isolate,
}

impl Net {
    /// Parse one `LIMES_LOCAL_SANDBOX_NET` value; empty means `share`.
    pub fn parse(raw: &str) -> Result<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "share" | "shared" => Ok(Self::Share),
            "isolate" | "isolated" | "none" => Ok(Self::Isolate),
            other => Err(anyhow!(
                "unknown LIMES_LOCAL_SANDBOX_NET={other:?}; use \"share\" or \"isolate\""
            )),
        }
    }

    /// Read the network mode from the environment.
    pub fn from_env() -> Result<Self> {
        Self::parse(&std::env::var(NET_ENV).unwrap_or_default())
    }

    /// The canonical spelling, for `limes doctor` and messages.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Share => "share",
            Self::Isolate => "isolate",
        }
    }
}

/// Which wrapper a command gets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Choice {
    /// Each command is wrapped in `bwrap`.
    Bwrap,
    /// The pre-bwrap path: `shell_prefix()` (`unshare -U -p` when available) or nothing.
    Legacy,
}

/// The binary to run, after `LIMES_BWRAP` (default `bwrap` from `PATH`).
pub fn binary_from_env() -> PathBuf {
    std::env::var_os(BINARY_ENV)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("bwrap"))
}

/// What this machine can do with bwrap, probed once.
///
/// The probes are deliberately the features the plan uses, not a version number: a host can
/// carry bwrap and still refuse the user namespace, or allow the user namespace and refuse
/// `/proc` inside a PID namespace (this repository's own dev container does the latter).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Probes {
    /// The path (or bare name) the probes ran, for diagnostics.
    pub attempted: PathBuf,
    /// The binary when `--version` answered; `None` when it could not even run.
    pub binary: Option<PathBuf>,
    /// The first line of `--version`, for `limes doctor`.
    pub version: Option<String>,
    /// Why the binary could not run, when it could not (the `io::Error` text).
    pub error: Option<String>,
    /// `bwrap --unshare-user ... true` worked.
    pub userns: bool,
    /// `bwrap --unshare-user --unshare-pid --proc /proc ... true` worked.
    pub pidns: bool,
    /// `bwrap --unshare-user --unshare-net ... true` worked.
    pub netns: bool,
}

impl Probes {
    /// bwrap can be executed at all.
    pub fn executable(&self) -> bool {
        self.binary.is_some()
    }

    /// bwrap can be executed *and* gives a command a user namespace: the minimum for a plan.
    pub fn usable(&self) -> bool {
        self.executable() && self.userns
    }

    /// `userns=ok, pidns=blocked, netns=ok`, for one-line diagnostics.
    pub fn summary(&self) -> String {
        format!(
            "userns={}, pidns={}, netns={}",
            status(self.userns),
            status(self.pidns),
            status(self.netns)
        )
    }

    /// The bwrap name `limes doctor` prints (`bwrap` when it could not run at all).
    pub fn binary_label(&self) -> String {
        self.binary
            .as_deref()
            .unwrap_or(&self.attempted)
            .display()
            .to_string()
    }

    /// Why the binary could not run, phrased for a person.
    fn missing_reason(&self) -> String {
        let attempted = if self.attempted.as_os_str().is_empty() {
            Path::new("bwrap")
        } else {
            self.attempted.as_path()
        };
        match &self.error {
            Some(error) => format!("{} could not be executed: {error}", attempted.display()),
            None => format!("{} could not be executed", attempted.display()),
        }
    }
}

fn status(ok: bool) -> &'static str {
    if ok {
        "ok"
    } else {
        "blocked"
    }
}

/// Probe the configured binary once per process.
pub fn probes() -> &'static Probes {
    static PROBES: OnceLock<Probes> = OnceLock::new();
    PROBES.get_or_init(|| probe(&binary_from_env()))
}

/// Probe one binary. Public so `limes doctor` and tests can ask about an explicit path.
///
/// No probe has a timeout: each is a `bwrap` invocation that either mounts and exits or
/// fails, and the failure modes are immediate (`ENOENT`, `EPERM`, a mount error). A host
/// where even that hangs has a broken kernel, not a slow probe.
pub fn probe(binary: &Path) -> Probes {
    let resolved = resolve_binary(binary);
    let mut probes = Probes {
        attempted: binary.to_path_buf(),
        ..Probes::default()
    };
    let binary = resolved.as_deref().unwrap_or(binary);
    let version = std::process::Command::new(binary)
        .arg("--version")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .output();
    match version {
        Ok(output) if output.status.success() => {
            probes.binary = Some(binary.to_path_buf());
            probes.version = String::from_utf8_lossy(&output.stdout)
                .lines()
                .next()
                .map(|line| line.trim().to_string())
                .filter(|line| !line.is_empty());
        }
        Ok(_) => {
            probes.error = Some("--version exited unsuccessfully".to_string());
            return probes;
        }
        Err(error) => {
            probes.error = Some(error.to_string());
            return probes;
        }
    }
    probes.userns = run_probe(binary, userns_probe_args());
    probes.pidns = run_probe(binary, pidns_probe_args());
    probes.netns = run_probe(binary, netns_probe_args());
    probes
}

/// The argument list of the user-namespace probe.
pub fn userns_probe_args() -> &'static [&'static str] {
    &["--unshare-user", "--ro-bind", "/", "/", "--", "true"]
}

/// The argument list of the PID-namespace probe (it needs a mountable `/proc` too).
pub fn pidns_probe_args() -> &'static [&'static str] {
    &[
        "--unshare-user",
        "--unshare-pid",
        "--ro-bind",
        "/",
        "/",
        "--proc",
        "/proc",
        "--",
        "true",
    ]
}

/// The argument list of the network-namespace probe.
pub fn netns_probe_args() -> &'static [&'static str] {
    &[
        "--unshare-user",
        "--unshare-net",
        "--ro-bind",
        "/",
        "/",
        "--",
        "true",
    ]
}

/// Resolve a bare program name through `PATH`, so `Probes::binary` and the plan carry an
/// absolute path (and a later `Command::new` cannot be steered by a changed `PATH`).
fn resolve_binary(binary: &Path) -> Option<PathBuf> {
    if binary.is_absolute() || binary.components().count() > 1 {
        return Some(binary.to_path_buf());
    }
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(binary);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

fn run_probe(binary: &Path, args: &[&str]) -> bool {
    std::process::Command::new(binary)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

/// The resolved local sandbox: the mode asked for, the probes, and what a command will get.
#[derive(Clone, Debug)]
pub struct Decision {
    /// The requested mode.
    pub mode: Mode,
    /// The requested network behaviour.
    pub net: Net,
    /// The wrapper a command actually gets.
    pub choice: Choice,
    /// The probes used for the decision (`Probes::default()` when the mode needs none).
    pub probes: Probes,
    /// Why this choice was made, when it was not the plain requested one.
    pub reason: String,
}

impl Decision {
    /// Whether a command gets its own PID namespace (bwrap with a working PID namespace).
    pub fn own_pid_namespace(&self) -> bool {
        self.choice == Choice::Bwrap && self.probes.pidns
    }
}

/// Decide the wrapper from an explicit mode, network choice and probe result.
///
/// Pure, so the matrix has unit tests and does not depend on this machine's namespaces.
pub fn decide(mode: Mode, net: Net, probes: Probes) -> Result<Decision> {
    match mode {
        Mode::None => Ok(Decision {
            mode,
            net,
            choice: Choice::Legacy,
            probes,
            reason: "LIMES_LOCAL_SANDBOX=none".to_string(),
        }),
        Mode::Auto => {
            let reason = if !probes.usable() {
                Some(if probes.executable() {
                    format!(
                        "bubblewrap cannot create a user namespace here ({})",
                        probes.binary_label()
                    )
                } else {
                    probes.missing_reason()
                })
            } else if net == Net::Isolate && !probes.netns {
                Some(format!(
                    "bubblewrap cannot create a network namespace here ({})",
                    probes.binary_label()
                ))
            } else {
                None
            };
            Ok(Decision {
                mode,
                net,
                choice: if reason.is_some() {
                    Choice::Legacy
                } else {
                    Choice::Bwrap
                },
                reason: reason.unwrap_or_default(),
                probes,
            })
        }
        Mode::Bwrap => {
            if !probes.executable() {
                bail!(
                    "LIMES_LOCAL_SANDBOX=bwrap, but {}. Install bubblewrap or set LIMES_BWRAP \
                     to its path, or use LIMES_LOCAL_SANDBOX=auto to fall back to the legacy \
                     user namespace.",
                    probes.missing_reason()
                );
            }
            if !probes.userns {
                bail!(
                    "LIMES_LOCAL_SANDBOX=bwrap, but {} cannot create a user namespace here \
                     (`--unshare-user` failed). Enable unprivileged user namespaces, or use \
                     LIMES_LOCAL_SANDBOX=auto to fall back to the legacy wrapper.",
                    probes.binary_label()
                );
            }
            if net == Net::Isolate && !probes.netns {
                bail!(
                    "LIMES_LOCAL_SANDBOX=bwrap with LIMES_LOCAL_SANDBOX_NET=isolate, but {} \
                     cannot create a network namespace here (`--unshare-net` failed). Use \
                     LIMES_LOCAL_SANDBOX_NET=share to keep this network namespace.",
                    probes.binary_label()
                );
            }
            Ok(Decision {
                mode,
                net,
                choice: Choice::Bwrap,
                reason: String::new(),
                probes,
            })
        }
    }
}

/// The once-per-process decision, from the environment and the cached probes.
///
/// Cached because it reads the environment and spawns probes: one answer per process, so a
/// command never runs under a different decision than the one `limes doctor` reported.
pub fn resolution() -> std::result::Result<&'static Decision, &'static str> {
    static RESOLUTION: OnceLock<std::result::Result<Decision, String>> = OnceLock::new();
    match RESOLUTION.get_or_init(|| {
        let mode = Mode::from_env().map_err(|error| format!("{error:#}"))?;
        let net = Net::from_env().map_err(|error| format!("{error:#}"))?;
        // `none` never runs bwrap, so it never pays for the probes.
        let probes = if mode == Mode::None {
            Probes::default()
        } else {
            probes().clone()
        };
        decide(mode, net, probes).map_err(|error| format!("{error:#}"))
    }) {
        Ok(decision) => Ok(decision),
        Err(error) => Err(error.as_str()),
    }
}

/// One `limes doctor` line: the mode, the binary, and the probe results.
///
/// Never fails: an unusable explicit mode is printed as `invalid: ...`, because `doctor` is
/// the command an operator runs to find that out.
pub fn doctor_line() -> String {
    match resolution() {
        Ok(decision) => {
            // `none` did not pay for probes; `doctor` can afford them to tell the whole truth.
            let probes = if decision.mode == Mode::None {
                probes()
            } else {
                &decision.probes
            };
            match decision.choice {
                Choice::Bwrap => format!(
                    "bwrap (mode={}, binary={}, {}, net={})",
                    decision.mode.as_str(),
                    probes.binary_label(),
                    probes.summary(),
                    decision.net.as_str()
                ),
                Choice::Legacy if decision.mode == Mode::None => format!(
                    "none (legacy unshare wrapper when available; {}, set LIMES_LOCAL_SANDBOX=auto \
                     for bwrap filesystem isolation)",
                    probes.summary()
                ),
                Choice::Legacy => format!(
                    "unshare (mode=auto, fell back: {}; {}; set LIMES_LOCAL_SANDBOX=bwrap to \
                     make this an error)",
                    decision.reason,
                    probes.summary()
                ),
            }
        }
        Err(error) => format!("invalid: {error}"),
    }
}

/// One read-only identity bind, or one writable one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BindMode {
    ReadOnly,
    ReadWrite,
}

/// Everything [BwrapPlan::build] needs, with the filesystem questions already answered.
#[derive(Clone, Debug)]
pub struct BwrapOptions {
    /// The bwrap executable.
    pub binary: PathBuf,
    /// Absolute directory the command runs in; bound read-write at the same path.
    pub workdir: PathBuf,
    /// Absolute session directory. Only some subdirectories of it are bound.
    pub session: PathBuf,
    /// Read-only identity binds that form the root, in order (missing ones are the caller's
    /// business: [minimal_root_paths] filters this machine).
    pub root_paths: Vec<PathBuf>,
    /// Extra read-only identity binds (a skills catalog, the MCP catalog directory). Only
    /// paths under a root bind are skipped, because they are already visible.
    pub ro_binds: Vec<PathBuf>,
    /// Host paths inside the workdir that must not be exposed through the workdir bind:
    /// the CLI's `LIMES_HOME=$work/.limes` layout is hidden with a fresh tmpfs before
    /// `<session>/memory`, `log/tasks`, `skills` and read-only catalogs are bound back in.
    pub hide_paths: Vec<PathBuf>,
    /// Regular files inside the workdir to replace with `/dev/null` (read-only): the
    /// console database and host-bridge state when `LIMES_HOME` *is* the workdir.
    pub hide_files: Vec<PathBuf>,
    /// Bind `<session>/log/tasks` read-write (it exists).
    pub bind_log_tasks: bool,
    /// Bind `<session>/skills` read-only (it exists).
    pub bind_session_skills: bool,
    /// Add `--unshare-net`.
    pub isolate_net: bool,
    /// Add `--unshare-pid` (the probe said it works).
    pub unshare_pid: bool,
}

impl BwrapOptions {
    /// Defaults for one session: this machine's minimal root, section `share`, no PID
    /// namespace unless a caller says the probe passed.
    pub fn new(
        binary: impl Into<PathBuf>,
        workdir: impl Into<PathBuf>,
        session: impl Into<PathBuf>,
    ) -> Self {
        Self {
            binary: binary.into(),
            workdir: workdir.into(),
            session: session.into(),
            root_paths: minimal_root_paths(),
            ro_binds: Vec::new(),
            hide_paths: Vec::new(),
            hide_files: Vec::new(),
            bind_log_tasks: false,
            bind_session_skills: false,
            isolate_net: false,
            unshare_pid: false,
        }
    }
}

/// The read-only root binds this machine has, in [MINIMAL_ROOT] order.
pub fn minimal_root_paths() -> Vec<PathBuf> {
    MINIMAL_ROOT
        .iter()
        .map(PathBuf::from)
        .filter(|path| path.exists())
        .collect()
}

/// A built `bwrap` argument list: binary plus arguments, ready for a `Command`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BwrapPlan {
    binary: PathBuf,
    args: Vec<OsString>,
}

impl BwrapPlan {
    /// Build the argument list. Pure: no process is spawned and nothing is written.
    ///
    /// The binds are emitted in a deliberate order: the root first, then the fixed mounts,
    /// then the writable/extra surfaces shallowest first, so a bind that is a descendant of
    /// another is mounted into the parent's view. Missing parent directories get `--dir`
    /// (again shallowest first), except where an identity bind already exposes them.
    pub fn build(options: &BwrapOptions) -> Result<Self> {
        require_absolute("workdir", &options.workdir)?;
        require_absolute("session", &options.session)?;
        if options.workdir == Path::new("/") {
            bail!("bwrap: refusing to bind the host root as the sandbox workdir");
        }
        if options.session == Path::new("/") {
            bail!("bwrap: refusing to bind the host root as the sandbox session directory");
        }
        // A workdir inside the session directory (or the session root itself) would bind
        // session internals writable; the model-facing task workdir is already constrained
        // inside the session workdir, and this is the defense-in-depth check for direct
        // callers. A workdir that *contains* the session is the CLI's `LIMES_HOME=$work/.limes`
        // layout, kept working: there the session root is exposed through the workdir bind,
        // so the "session root unmounted" guarantee assumes the deployment's separate
        // `/state` and `/work` paths (see docs/limitations.md).
        if options.workdir == options.session || options.workdir.starts_with(&options.session) {
            bail!(
                "bwrap: refusing a workdir that is the session directory or inside it: {}",
                options.workdir.display()
            );
        }
        for (what, path) in [
            ("workdir", &options.workdir),
            ("session", &options.session),
        ] {
            if let Ok(meta) = std::fs::symlink_metadata(path) {
                if meta.file_type().is_symlink() {
                    bail!(
                        "bwrap: refusing a symlinked {what} directory {}",
                        path.display()
                    );
                }
            }
        }

        let mut layout = Layout::default();
        for flag in ["--unshare-user", "--unshare-ipc", "--unshare-uts"] {
            layout.flag(flag);
        }
        if options.unshare_pid {
            layout.flag("--unshare-pid");
        }
        if options.isolate_net {
            layout.flag("--unshare-net");
        }
        layout.flag("--die-with-parent");
        layout.flag("--new-session");
        layout.flag("--cap-drop");
        layout.value("ALL");

        // The root, in the caller's order: read-only identity binds.
        for root in &options.root_paths {
            layout.bind(BindMode::ReadOnly, root)?;
        }
        // Fixed mounts. `--dev`/`--proc` are not identity binds; `/tmp` is a fresh tmpfs.
        layout.fixed("--dev", Path::new("/dev"));
        layout.fixed("--proc", Path::new("/proc"));
        layout.fixed("--tmpfs", Path::new(SANDBOX_TMP));

        // The workdir is bound first: it is the command's tree and every other writable
        // surface is either outside it (a deployment's /state) or nested inside it (the
        // CLI's `LIMES_HOME=$work/.limes`). Any nested home is hidden right after the
        // workdir bind, before the session's safe subdirectories are bound back in.
        layout.bind(BindMode::ReadWrite, &options.workdir)?;
        let mut hides = options.hide_paths.clone();
        hides.sort_by(|left, right| depth(left).cmp(&depth(right)).then_with(|| left.cmp(right)));
        for hide in hides {
            if hide != options.workdir && hide.starts_with(&options.workdir) {
                layout.hide(&hide);
            }
        }
        for file in &options.hide_files {
            if file.starts_with(&options.workdir) {
                layout.hide_file(file);
            }
        }
        // Remaining writable and extra surfaces, shallowest first so a nested bind lands in
        // its parent (including inside a hidden home's fresh tmpfs).
        let mut surfaces = vec![
            (BindMode::ReadWrite, options.session.join(MEMORY_DIR), true),
        ];
        if options.bind_log_tasks {
            surfaces.push((
                BindMode::ReadWrite,
                options.session.join(LOG_TASKS_DIR),
                true,
            ));
        }
        if options.bind_session_skills {
            surfaces.push((
                BindMode::ReadOnly,
                options.session.join(SESSION_SKILLS_DIR),
                false,
            ));
        }
        for extra in &options.ro_binds {
            surfaces.push((BindMode::ReadOnly, extra.clone(), false));
        }
        surfaces.sort_by(|left, right| {
            depth(&left.1)
                .cmp(&depth(&right.1))
                .then_with(|| left.1.cmp(&right.1))
        });
        let mut seen: Vec<PathBuf> = Vec::new();
        for (mode, path, required) in surfaces {
            if seen.contains(&path) {
                continue;
            }
            if !required && layout.visible(&path) {
                // A root bind (or an earlier surface) already exposes it.
                continue;
            }
            seen.push(path.clone());
            layout.bind(mode, &path)?;
        }

        layout.value_pair_os("--chdir", options.workdir.as_os_str());
        layout.value_pair("--setenv", "HOME");
        layout.value(SANDBOX_TMP);
        layout.value_pair("--setenv", "TMPDIR");
        layout.value(SANDBOX_TMP);
        layout.value_pair("--setenv", "PATH");
        layout.value(SANDBOX_PATH);

        Ok(Self {
            binary: options.binary.clone(),
            args: layout.args,
        })
    }

    /// The bwrap executable.
    pub fn binary(&self) -> &Path {
        &self.binary
    }

    /// The arguments, without the program name.
    pub fn args(&self) -> &[OsString] {
        &self.args
    }

    /// The arguments as lossy strings, for tests, logs and `limes doctor`.
    pub fn argv(&self) -> Vec<String> {
        self.args
            .iter()
            .map(|argument| argument.to_string_lossy().into_owned())
            .collect()
    }
}

/// Paths that `limes` should expose read-only in a bwrap command: the skills catalog and the
/// directory of the MCP catalog.
///
/// Nothing here is a credential: the skills are files the prompt points at, and the MCP
/// catalog names servers and tools (the gateway holds the server keys). A path that does not
/// exist is skipped, so a machine without either does not fail every command.
pub fn read_only_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    let skills = std::env::var_os("LIMES_SKILLS")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/skills"));
    if let Some(skills) = absolute_existing_dir(&skills) {
        dirs.push(skills);
    }
    let catalog = std::env::var_os("LIMES_MCP_CATALOG")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/mcp/catalog.json"));
    if let Some(parent) = catalog.parent() {
        if let Some(parent) = absolute_existing_dir(parent) {
            dirs.push(parent);
        }
    }
    dirs
}

fn absolute_existing_dir(path: &Path) -> Option<PathBuf> {
    let absolute = std::path::absolute(path).ok()?;
    if absolute.is_dir() {
        Some(absolute)
    } else {
        None
    }
}

/// Host-owned home subdirectories hidden with a tmpfs when `LIMES_HOME` *is* the workdir.
/// The workdir itself cannot be hidden, so these known private trees are hidden instead;
/// the rest of the workdir (the model's own files) stays visible.
const PRIVATE_HOME_DIRS: &[&str] = &[
    "sessions",
    "human",
    "audit",
    "files",
    "uploads",
    "workspaces",
    "ephemeral",
    "mcp",
    "tools",
];

/// Host-owned home files hidden with a read-only `/dev/null` bind when `LIMES_HOME` is the
/// workdir (regular files cannot be tmpfs-mounted).
const PRIVATE_HOME_FILES: &[&str] = &[
    "console.db",
    "console.db-wal",
    "console.db-shm",
    "host-bridge.json",
];

/// `(home, sessions)` when the session is `<home>/sessions/<id>` with the sessions root
/// inside `workdir`; otherwise no nested hidden state is involved.
fn nested_home(workdir: &Path, session: &Path) -> Option<(PathBuf, PathBuf)> {
    let sessions = session.parent()?;
    if sessions.file_name().and_then(|name| name.to_str()) != Some("sessions") {
        return None;
    }
    let home = sessions.parent()?;
    if !sessions.starts_with(workdir) {
        return None;
    }
    Some((home.to_path_buf(), sessions.to_path_buf()))
}

/// Host paths to hide behind a tmpfs because a workdir bind would otherwise expose them.
///
/// The CLI convenience `LIMES_HOME=$work/.limes` puts the session directory (and `human/`,
/// `console.db`, other sessions) inside the bound workdir. When `LIMES_HOME` is strictly
/// inside the workdir, hide the whole home and bind back only `memory/`, `log/tasks/`,
/// `skills/` and catalogs; when `LIMES_HOME` *is* the workdir (the workdir itself cannot be
/// hidden), hide every existing private home tree (`sessions/`, `human/`, `audit/`, `files/`,
/// `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/`) and leave the model's own files
/// visible. A deployment's separate `/state` and `/work` needs no hiding; a workdir nested
/// inside the home exposes only the workdir.
fn hidden_paths(workdir: &Path, session: &Path) -> Vec<PathBuf> {
    let Some((home, _sessions)) = nested_home(workdir, session) else {
        return Vec::new();
    };
    if home == workdir {
        PRIVATE_HOME_DIRS
            .iter()
            .map(|name| home.join(name))
            .filter(|path| path.is_dir())
            .collect()
    } else if home.starts_with(workdir) {
        vec![home]
    } else {
        Vec::new()
    }
}

/// Existing host-owned home files to replace with `/dev/null` when `LIMES_HOME` is the
/// workdir; empty for every other layout (a nested home is hidden wholesale, a deployment's
/// home is outside the workdir).
fn hidden_files(workdir: &Path, session: &Path) -> Vec<PathBuf> {
    let Some((home, _)) = nested_home(workdir, session) else {
        return Vec::new();
    };
    if home != workdir {
        return Vec::new();
    }
    PRIVATE_HOME_FILES
        .iter()
        .map(|name| home.join(name))
        .filter(|path| path.is_file())
        .collect()
}

/// The bwrap command for one session, or `None` when the resolved choice is the legacy path.
///
/// This is the only function that touches the environment; [BwrapPlan::build] and [decide]
/// are pure and unit-tested. Errors here mean a configuration that cannot be honoured (an
/// explicit `bwrap` whose probes failed, an unusable workdir); the caller reports them as a
/// clear failure instead of running the command unconfined.
pub fn bwrap_plan(workdir: &Path, session: &Path) -> Result<Option<BwrapPlan>> {
    let decision = resolution().map_err(|error| anyhow!("{error}"))?;
    if decision.choice != Choice::Bwrap {
        return Ok(None);
    }
    let binary = decision
        .probes
        .binary
        .clone()
        .unwrap_or_else(|| decision.probes.attempted.clone());
    let workdir = absolute_existing_dir(workdir).ok_or_else(|| {
        anyhow!(
            "bwrap: workdir {} is not an existing directory",
            workdir.display()
        )
    })?;
    let session = absolute_existing_dir(session).ok_or_else(|| {
        anyhow!(
            "bwrap: session directory {} is not an existing directory",
            session.display()
        )
    })?;
    let hide_paths = hidden_paths(&workdir, &session);
    let hide_files = hidden_files(&workdir, &session);
    let mut options = BwrapOptions::new(binary, workdir, session);
    options.hide_paths = hide_paths;
    options.hide_files = hide_files;
    options.isolate_net = decision.net == Net::Isolate;
    // A PID namespace is a capability, not a requirement: this container can mount a fresh
    // `/proc` but cannot mount it inside a new PID namespace.
    options.unshare_pid = decision.probes.pidns;
    options.bind_log_tasks = options.session.join(LOG_TASKS_DIR).is_dir();
    options.bind_session_skills = options.session.join(SESSION_SKILLS_DIR).is_dir();
    options.ro_binds = read_only_dirs();
    Ok(Some(BwrapPlan::build(&options)?))
}

/// Whether a running command gets its own PID namespace. Used by `command_isolation()`.
pub fn own_pid_namespace() -> bool {
    match resolution() {
        Ok(decision) => decision.own_pid_namespace(),
        Err(_) => false,
    }
}

fn require_absolute(what: &str, path: &Path) -> Result<()> {
    if path.is_absolute() {
        Ok(())
    } else {
        bail!(
            "bwrap: {what} must be an absolute path (got {})",
            path.display()
        )
    }
}

/// Number of path components, used to mount the shallower bind first.
fn depth(path: &Path) -> usize {
    path.components()
        .filter(|component| !matches!(component, Component::RootDir))
        .count()
}

/// Accumulates bwrap arguments and tracks which paths already exist in the new root.
#[derive(Default)]
struct Layout {
    args: Vec<OsString>,
    /// Mount points already emitted, in order (identity binds and fixed mounts).
    mounts: Vec<PathBuf>,
    /// Identity binds: their source is the same host path, so every host descendant is
    /// visible in the sandbox without a second bind or a `--dir`.
    identity: Vec<PathBuf>,
    /// Directories known to exist in the sandbox (mount points and `--dir` targets).
    created: Vec<PathBuf>,
    /// Host paths hidden behind a fresh tmpfs (the CLI's nested `LIMES_HOME`).
    hidden: Vec<PathBuf>,
}

impl Layout {
    fn flag(&mut self, flag: &str) {
        self.args.push(OsString::from(flag));
    }

    fn value(&mut self, value: &str) {
        self.args.push(OsString::from(value));
    }

    fn value_pair(&mut self, flag: &str, value: &str) {
        self.flag(flag);
        self.value(value);
    }

    fn value_pair_os(&mut self, flag: &str, value: &std::ffi::OsStr) {
        self.flag(flag);
        self.args.push(value.to_os_string());
    }

    /// A fixed mount (`--dev /dev`, `--proc /proc`, `--tmpfs /tmp`): the path exists in the
    /// sandbox but its host contents are not exposed.
    fn fixed(&mut self, flag: &str, target: &Path) {
        self.flag(flag);
        self.args.push(target.as_os_str().to_os_string());
        self.mounts.push(target.to_path_buf());
        self.created.push(target.to_path_buf());
    }

    /// Mount a fresh tmpfs over `target`, hiding whatever the workdir bind exposed there.
    fn hide(&mut self, target: &Path) {
        self.fixed("--tmpfs", target);
        self.hidden.push(target.to_path_buf());
    }

    /// Replace a host file with `/dev/null` read-only: it stays in the view but cannot be
    /// read or written (used for `console.db*` and `host-bridge.json` when LIMES_HOME is the
    /// workdir).
    fn hide_file(&mut self, target: &Path) {
        self.ensure_parents(target);
        self.flag("--ro-bind");
        self.args.push(std::ffi::OsString::from("/dev/null"));
        self.args.push(target.as_os_str().to_os_string());
        self.mounts.push(target.to_path_buf());
        self.hidden.push(target.to_path_buf());
        self.created.push(target.to_path_buf());
    }

    /// A path hidden behind a `--tmpfs` (its own target or a descendant) is not exposed by
    /// the workdir identity bind any more.
    fn under_hidden(&self, path: &Path) -> bool {
        self.hidden
            .iter()
            .any(|hide| path == hide || path.starts_with(hide))
    }

    /// A path that a host identity bind already exposes: no need to bind it again.
    ///
    /// Fixed mounts (`/dev`, `/proc`, `/tmp`) are *not* identity binds and do not count: a
    /// session under `/tmp` is not visible just because `/tmp` is a fresh tmpfs. A path under
    /// a hidden root is not visible through the workdir either.
    fn visible(&self, path: &Path) -> bool {
        !self.under_hidden(path)
            && self
                .identity
                .iter()
                .any(|mount| path == mount || path.starts_with(mount))
    }

    /// Emit `--dir` for missing parents, then `--bind`/`--ro-bind source target`.
    fn bind(&mut self, mode: BindMode, path: &Path) -> Result<()> {
        self.ensure_parents(path);
        self.flag(match mode {
            BindMode::ReadOnly => "--ro-bind",
            BindMode::ReadWrite => "--bind",
        });
        self.args.push(path.as_os_str().to_os_string());
        self.args.push(path.as_os_str().to_os_string());
        self.mounts.push(path.to_path_buf());
        self.identity.push(path.to_path_buf());
        self.created.push(path.to_path_buf());
        Ok(())
    }

    fn ensure_parents(&mut self, target: &Path) {
        let mut parents: Vec<&Path> = target.ancestors().skip(1).collect();
        parents.reverse();
        for parent in parents {
            if parent == Path::new("/") || self.created.iter().any(|created| created == parent) {
                continue;
            }
            // A parent that a host identity bind already exposes exists in the mount view;
            // creating it would be a mkdir inside a read-only mount (`/usr/...`). A fixed
            // mount is different: `/tmp` is a fresh tmpfs, so a room under it has to be made,
            // and a hidden root is a fresh tmpfs too, so rooms inside it need `--dir` even
            // though the workdir identity bind would otherwise cover them.
            if !self.under_hidden(parent)
                && self.identity.iter().any(|mount| parent.starts_with(mount))
                && parent.exists()
            {
                continue;
            }
            self.flag("--dir");
            self.args.push(parent.as_os_str().to_os_string());
            self.created.push(parent.to_path_buf());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("limes-bwrap-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn test_options(workdir: &Path, session: &Path) -> BwrapOptions {
        let mut options = BwrapOptions::new(
            "/usr/bin/bwrap",
            workdir.to_path_buf(),
            session.to_path_buf(),
        );
        // Keep unit tests independent of the machine's layout.
        options.root_paths = vec![PathBuf::from("/usr"), PathBuf::from("/etc")];
        options
    }

    fn argv(options: &BwrapOptions) -> Vec<String> {
        BwrapPlan::build(options).unwrap().argv()
    }

    fn has_pair(argv: &[String], flag: &str, value: &str) -> bool {
        argv.windows(2)
            .any(|pair| pair[0] == flag && pair[1] == value)
    }

    fn pair_index(argv: &[String], flag: &str, value: &str) -> Option<usize> {
        argv.windows(2)
            .position(|pair| pair[0] == flag && pair[1] == value)
    }

    // -- parsing ------------------------------------------------------------------

    #[test]
    fn the_mode_is_parsed_strictly_and_defaults_to_none() {
        assert_eq!(Mode::parse("").unwrap(), Mode::None);
        assert_eq!(Mode::parse("none").unwrap(), Mode::None);
        assert_eq!(Mode::parse(" AUTO ").unwrap(), Mode::Auto);
        assert_eq!(Mode::parse("bwrap").unwrap(), Mode::Bwrap);
        let error = Mode::parse("nsjail").unwrap_err().to_string();
        assert!(error.contains("LIMES_LOCAL_SANDBOX"), "{error}");
        assert!(error.contains("nsjail"), "{error}");
    }

    #[test]
    fn the_network_mode_is_parsed_strictly_and_defaults_to_share() {
        assert_eq!(Net::parse("").unwrap(), Net::Share);
        assert_eq!(Net::parse("share").unwrap(), Net::Share);
        assert_eq!(Net::parse("Isolate").unwrap(), Net::Isolate);
        let error = Net::parse("bridge").unwrap_err().to_string();
        assert!(error.contains("LIMES_LOCAL_SANDBOX_NET"), "{error}");
    }

    // -- probes and the decision matrix ------------------------------------------

    #[test]
    fn the_decision_honours_none_without_touching_bwrap() {
        let probes = Probes {
            binary: Some(PathBuf::from("/usr/bin/bwrap")),
            userns: true,
            ..Probes::default()
        };
        let decision = decide(Mode::None, Net::Share, probes).unwrap();
        assert_eq!(decision.choice, Choice::Legacy);
        assert!(decision.reason.contains("none"), "{}", decision.reason);
    }

    #[test]
    fn auto_uses_bwrap_when_the_user_namespace_works() {
        let probes = Probes {
            binary: Some(PathBuf::from("/usr/bin/bwrap")),
            userns: true,
            pidns: false,
            netns: true,
            ..Probes::default()
        };
        let decision = decide(Mode::Auto, Net::Share, probes).unwrap();
        assert_eq!(decision.choice, Choice::Bwrap);
        assert!(decision.reason.is_empty(), "{}", decision.reason);
        assert!(!decision.own_pid_namespace());
    }

    #[test]
    fn auto_falls_back_with_a_reason_when_bwrap_is_missing() {
        let probes = Probes {
            attempted: PathBuf::from("/usr/bin/bwrap"),
            error: Some("No such file or directory (os error 2)".to_string()),
            ..Probes::default()
        };
        let decision = decide(Mode::Auto, Net::Share, probes).unwrap();
        assert_eq!(decision.choice, Choice::Legacy);
        assert!(
            decision.reason.contains("/usr/bin/bwrap"),
            "{}",
            decision.reason
        );
        assert!(
            decision.reason.contains("No such file"),
            "{}",
            decision.reason
        );
    }

    #[test]
    fn auto_falls_back_when_the_user_namespace_is_blocked() {
        let probes = Probes {
            binary: Some(PathBuf::from("/usr/bin/bwrap")),
            userns: false,
            ..Probes::default()
        };
        let decision = decide(Mode::Auto, Net::Share, probes).unwrap();
        assert_eq!(decision.choice, Choice::Legacy);
        assert!(
            decision.reason.contains("user namespace"),
            "{}",
            decision.reason
        );
    }

    #[test]
    fn auto_falls_back_when_isolation_is_requested_but_netns_is_blocked() {
        let probes = Probes {
            binary: Some(PathBuf::from("bwrap")),
            userns: true,
            netns: false,
            ..Probes::default()
        };
        let decision = decide(Mode::Auto, Net::Isolate, probes).unwrap();
        assert_eq!(decision.choice, Choice::Legacy);
        assert!(
            decision.reason.contains("network namespace"),
            "{}",
            decision.reason
        );
    }

    #[test]
    fn explicit_bwrap_refuses_to_start_when_it_cannot_run() {
        let error = decide(Mode::Bwrap, Net::Share, Probes::default())
            .unwrap_err()
            .to_string();
        assert!(error.contains("LIMES_LOCAL_SANDBOX=bwrap"), "{error}");
        assert!(error.contains("LIMES_BWRAP"), "{error}");

        let blocked = Probes {
            binary: Some(PathBuf::from("/usr/bin/bwrap")),
            userns: false,
            ..Probes::default()
        };
        let error = decide(Mode::Bwrap, Net::Share, blocked)
            .unwrap_err()
            .to_string();
        assert!(error.contains("user namespace"), "{error}");

        let no_netns = Probes {
            binary: Some(PathBuf::from("/usr/bin/bwrap")),
            userns: true,
            netns: false,
            ..Probes::default()
        };
        let error = decide(Mode::Bwrap, Net::Isolate, no_netns)
            .unwrap_err()
            .to_string();
        assert!(error.contains("network namespace"), "{error}");
    }

    #[test]
    fn explicit_bwrap_accepts_a_working_user_namespace_without_a_pid_namespace() {
        let probes = Probes {
            binary: Some(PathBuf::from("/usr/bin/bwrap")),
            userns: true,
            pidns: false,
            netns: false,
            ..Probes::default()
        };
        let decision = decide(Mode::Bwrap, Net::Share, probes.clone()).unwrap();
        assert_eq!(decision.choice, Choice::Bwrap);
        assert!(!decision.own_pid_namespace());
        assert_eq!(decision.probes, probes);
    }

    #[test]
    fn probing_a_missing_binary_is_a_clean_negative() {
        let probes = probe(Path::new("/nonexistent/limes-bwrap"));
        assert!(!probes.executable());
        assert!(!probes.usable());
        assert!(!probes.userns && !probes.pidns && !probes.netns);
        assert!(probes.missing_reason().contains("/nonexistent/limes-bwrap"));
    }

    #[test]
    fn the_probes_are_cached_once() {
        assert!(std::ptr::eq(probes(), probes()));
    }

    // -- the plan ------------------------------------------------------------------

    #[test]
    fn the_plan_pins_the_namespaces_and_the_flags() {
        let dir = scratch("flags");
        let work = dir.join("work");
        let session = dir.join("session");
        fs::create_dir_all(&work).unwrap();
        fs::create_dir_all(session.join("memory")).unwrap();

        let args = argv(&test_options(&work, &session));
        for flag in [
            "--unshare-user",
            "--unshare-ipc",
            "--unshare-uts",
            "--die-with-parent",
            "--new-session",
        ] {
            assert!(
                args.iter().any(|argument| argument == flag),
                "missing {flag}: {args:?}"
            );
        }
        assert!(has_pair(&args, "--cap-drop", "ALL"), "{args:?}");
        assert!(
            has_pair(&args, "--chdir", &work.display().to_string()),
            "{args:?}"
        );
        assert!(has_pair(&args, "--setenv", "HOME"), "{args:?}");
        assert!(has_pair(&args, "--setenv", "TMPDIR"), "{args:?}");
        assert!(has_pair(&args, "--setenv", "PATH"), "{args:?}");
        assert!(
            !args.iter().any(|argument| argument == "--unshare-pid"),
            "{args:?}"
        );
        assert!(
            !args.iter().any(|argument| argument == "--unshare-net"),
            "{args:?}"
        );
    }

    #[test]
    fn pid_and_network_namespaces_are_opt_in() {
        let dir = scratch("optional");
        let work = dir.join("work");
        let session = dir.join("session");
        fs::create_dir_all(&work).unwrap();
        fs::create_dir_all(session.join("memory")).unwrap();

        let mut options = test_options(&work, &session);
        options.unshare_pid = true;
        options.isolate_net = true;
        let args = argv(&options);
        assert!(
            args.iter().any(|argument| argument == "--unshare-pid"),
            "{args:?}"
        );
        assert!(
            args.iter().any(|argument| argument == "--unshare-net"),
            "{args:?}"
        );
    }

    #[test]
    fn the_root_is_bound_read_only_before_everything_else() {
        let dir = scratch("root");
        let work = dir.join("work");
        let session = dir.join("session");
        fs::create_dir_all(&work).unwrap();
        fs::create_dir_all(session.join("memory")).unwrap();

        let args = argv(&test_options(&work, &session));
        let usr = pair_index(&args, "--ro-bind", "/usr").expect("a /usr bind");
        let etc = pair_index(&args, "--ro-bind", "/etc").expect("a /etc bind");
        let work_bind =
            pair_index(&args, "--bind", &work.display().to_string()).expect("a workdir bind");
        assert!(usr < etc && etc < work_bind, "{args:?}");
        // `--dev`, `--proc` and the tmpfs come after the root and before the writable surface.
        let dev = pair_index(&args, "--dev", "/dev").expect("a /dev mount");
        let tmp = pair_index(&args, "--tmpfs", "/tmp").expect("a /tmp mount");
        assert!(etc < dev && dev < work_bind, "{args:?}");
        assert!(dev < tmp && tmp < work_bind, "{args:?}");
    }

    #[test]
    fn the_workdir_and_the_memory_directory_are_writable_at_their_absolute_paths() {
        let dir = scratch("writable");
        let work = dir.join("work");
        let session = dir.join("session");
        fs::create_dir_all(&work).unwrap();
        fs::create_dir_all(session.join("memory")).unwrap();

        let args = argv(&test_options(&work, &session));
        assert!(
            has_pair(&args, "--bind", &work.display().to_string()),
            "{args:?}"
        );
        let memory = session.join("memory");
        assert!(
            has_pair(&args, "--bind", &memory.display().to_string()),
            "{args:?}"
        );
    }

    #[test]
    fn the_session_root_is_never_bound_but_its_safe_subdirectories_are() {
        let dir = scratch("session-root");
        let work = dir.join("work");
        let session = dir.join("session");
        fs::create_dir_all(&work).unwrap();
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::create_dir_all(session.join("log/tasks")).unwrap();
        fs::create_dir_all(session.join("skills")).unwrap();

        let mut options = test_options(&work, &session);
        options.bind_log_tasks = true;
        options.bind_session_skills = true;
        options.ro_binds = vec![session.join("skills")]; // covered by the session bind
        let args = argv(&options);
        let session_text = session.display().to_string();
        // No bind targets the session root itself (a source and a target are adjacent).
        for window in args.windows(3) {
            if window[0] == "--bind" || window[0] == "--ro-bind" {
                assert_ne!(window[1], session_text, "session root bound: {args:?}");
            }
        }
        assert!(has_pair(
            &args,
            "--bind",
            &session.join("log/tasks").display().to_string()
        ));
        assert!(has_pair(
            &args,
            "--ro-bind",
            &session.join("skills").display().to_string()
        ));
        // The interesting files of the session root are absent from the whole argument list.
        for secret in ["meta.json", "exec.jsonl", "host.pid", "inbox.jsonl"] {
            assert!(
                !args.iter().any(|argument| argument.contains(secret)),
                "{secret} leaked into {args:?}"
            );
        }
    }

    #[test]
    fn extra_read_only_surfaces_exist_and_are_not_rebound_under_the_root() {
        let dir = scratch("ro-binds");
        let work = dir.join("work");
        let session = dir.join("session");
        let skills = dir.join("catalog/skills");
        fs::create_dir_all(&work).unwrap();
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::create_dir_all(&skills).unwrap();

        let mut options = test_options(&work, &session);
        options.ro_binds = vec![skills.clone()];
        let args = argv(&options);
        assert!(
            has_pair(&args, "--ro-bind", &skills.display().to_string()),
            "{args:?}"
        );

        // A path already exposed by a root bind is not bound again.
        let mut options = test_options(&work, &session);
        options.root_paths = vec![dir.clone()];
        options.ro_binds = vec![skills.clone()];
        let args = argv(&options);
        assert!(
            !has_pair(&args, "--ro-bind", &skills.display().to_string()),
            "{args:?}"
        );
        assert!(has_pair(&args, "--ro-bind", &dir.display().to_string()));
    }

    #[test]
    fn missing_parents_get_dir_entries_before_the_bind() {
        let dir = scratch("parents");
        let work = dir.join("deep/nested/work");
        let session = dir.join("state/sessions/one");
        fs::create_dir_all(&work).unwrap();
        fs::create_dir_all(session.join("memory")).unwrap();

        let args = argv(&test_options(&work, &session));
        let parent = dir.join("deep/nested").display().to_string();
        let dir_entry = pair_index(&args, "--dir", &parent).expect("a parent --dir");
        let work_bind =
            pair_index(&args, "--bind", &work.display().to_string()).expect("a workdir bind");
        assert!(dir_entry < work_bind, "{args:?}");

        let session_parent = dir.join("state/sessions").display().to_string();
        let session_dir = pair_index(&args, "--dir", &session_parent).expect("a session --dir");
        let memory = session.join("memory");
        let memory_bind =
            pair_index(&args, "--bind", &memory.display().to_string()).expect("a memory bind");
        assert!(session_dir < memory_bind, "{args:?}");
        // Each parent is created once, even though the workdir and the memory share ancestors.
        assert_eq!(
            args.windows(2)
                .filter(|pair| pair[0] == "--dir" && pair[1] == parent)
                .count(),
            1,
            "{args:?}"
        );
    }

    #[test]
    fn a_session_inside_the_workdir_is_bound_after_the_workdir() {
        let dir = scratch("nested");
        let work = dir.join("work");
        let session = work.join(".limes/sessions/one");
        fs::create_dir_all(session.join("memory")).unwrap();
        fs::create_dir_all(session.join("log/tasks")).unwrap();
        let home = work.join(".limes");

        // A nested LIMES_HOME is hidden with a fresh tmpfs after the workdir bind, before
        // the session's safe subdirectories are bound back inside that tmpfs.
        assert_eq!(hidden_paths(&work, &session), vec![home.clone()]);
        let mut options = test_options(&work, &session);
        options.hide_paths = hidden_paths(&work, &session);
        options.bind_log_tasks = true;
        let args = BwrapPlan::build(&options).unwrap().argv();
        let work_bind =
            pair_index(&args, "--bind", &work.display().to_string()).expect("a workdir bind");
        let home_tmpfs =
            pair_index(&args, "--tmpfs", &home.display().to_string()).expect("a home tmpfs");
        let memory = session.join("memory");
        let memory_bind =
            pair_index(&args, "--bind", &memory.display().to_string()).expect("a memory bind");
        assert!(work_bind < home_tmpfs, "{args:?}");
        assert!(home_tmpfs < memory_bind, "{args:?}");
        let session_text = session.display().to_string();
        assert!(
            pair_index(&args, "--bind", &session_text).is_none()
                && pair_index(&args, "--ro-bind", &session_text).is_none(),
            "the session root itself must not be bound: {args:?}"
        );

        // When LIMES_HOME *is* the workdir, the workdir itself cannot be hidden: every
        // existing private home tree is hidden and known host files are replaced with
        // /dev/null, while the model's own files stay visible.
        let same = work.join("sessions/one");
        fs::create_dir_all(same.join("memory")).unwrap();
        fs::create_dir_all(work.join("human")).unwrap();
        fs::create_dir_all(work.join("audit")).unwrap();
        fs::write(work.join("console.db"), "console secret").unwrap();
        fs::write(work.join("keep.txt"), "work file").unwrap();
        let hidden = hidden_paths(&work, &same);
        for expected in [
            work.join("sessions"),
            work.join("human"),
            work.join("audit"),
        ] {
            assert!(hidden.contains(&expected), "missing {expected:?} in {hidden:?}");
        }
        assert!(!hidden.contains(&work.join("keep.txt")));
        let files = hidden_files(&work, &same);
        assert_eq!(files, vec![work.join("console.db")]);
        let mut options = test_options(&work, &same);
        options.hide_paths = hidden;
        options.hide_files = files;
        let args = BwrapPlan::build(&options).unwrap().argv();
        assert!(
            pair_index(&args, "--tmpfs", &work.join("sessions").display().to_string()).is_some()
        );
        assert!(
            pair_index(&args, "--tmpfs", &work.join("human").display().to_string()).is_some()
        );
        assert!(args.windows(3).any(|window| {
            window[0] == "--ro-bind"
                && window[1] == "/dev/null"
                && window[2] == work.join("console.db").display().to_string()
        }));
        // A home outside the workdir needs no hiding.
        let elsewhere = dir.join("state/sessions/one");
        fs::create_dir_all(elsewhere.join("memory")).unwrap();
        assert!(hidden_paths(&work, &elsewhere).is_empty());
        assert!(hidden_files(&work, &elsewhere).is_empty());
        // A workdir that is a sessions root (home outside it) hides nothing; the sessions
        // root is the workdir itself and must not be replaced with a tmpfs.
        let sessions_root = dir.join("state/sessions");
        assert!(hidden_paths(&sessions_root, &elsewhere).is_empty());
        assert!(hidden_files(&sessions_root, &elsewhere).is_empty());
    }

    #[test]
    fn relative_and_root_paths_are_refused() {
        let dir = scratch("refused");
        let session = dir.join("session");
        fs::create_dir_all(session.join("memory")).unwrap();

        let mut options = BwrapOptions::new("/usr/bin/bwrap", "relative/work", session.clone());
        options.root_paths = vec![PathBuf::from("/usr")];
        let error = BwrapPlan::build(&options).unwrap_err().to_string();
        assert!(error.contains("absolute"), "{error}");

        let mut options = BwrapOptions::new("/usr/bin/bwrap", "/", session.clone());
        options.root_paths = vec![PathBuf::from("/usr")];
        let error = BwrapPlan::build(&options).unwrap_err().to_string();
        assert!(error.contains("refusing"), "{error}");

        // A workdir inside the session (or the session root itself) is refused: it would
        // bind session internals writable.
        for inside in [session.clone(), session.join("work")] {
            fs::create_dir_all(&inside).unwrap();
            let options = test_options(&inside, &session);
            let error = BwrapPlan::build(&options).unwrap_err().to_string();
            assert!(error.contains("refusing"), "{error}");
        }
        // A symlinked workdir is refused instead of followed into another directory.
        #[cfg(unix)]
        {
            let target = dir.join("work");
            fs::create_dir_all(&target).unwrap();
            let link = dir.join("link");
            std::os::unix::fs::symlink(&target, &link).unwrap();
            let options = test_options(&link, &session);
            let error = BwrapPlan::build(&options).unwrap_err().to_string();
            assert!(error.contains("symlinked"), "{error}");
        }
    }

    #[test]
    fn the_default_root_is_this_machines_existing_system_directories() {
        for path in minimal_root_paths() {
            assert!(path.is_absolute(), "{}", path.display());
            assert!(path.is_dir(), "{}", path.display());
        }
    }

    #[test]
    fn the_default_path_is_deterministic_and_does_not_include_a_home_directory() {
        assert!(SANDBOX_PATH.starts_with("/usr/local/sbin:"));
        assert!(!SANDBOX_PATH.contains("/root"));
    }
}
