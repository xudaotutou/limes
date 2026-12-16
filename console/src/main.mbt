///|
extern "C" fn limes_console_install_shutdown_signals() = "limes_console_install_shutdown_signals"

///|
extern "C" fn limes_console_shutdown_requested() -> Int32 = "limes_console_shutdown_requested"

///|
fn fail(message : String) -> Unit {
  eprintln("limes-console: \{message}")
  @env.exit(2)
}

///|
/// Startup lines go to stdout and are flushed immediately: a container runtime
/// reads them before the process exits, and port 0 is only useful if the chosen
/// port is visible while the server is still running.
async fn print_line(line : String) -> Unit {
  @stdio.stdout.write(@utf8.encode(line + "\n"))
  @io.BinaryWriter::flush_partial_data(@stdio.stdout)
}

///|
/// Diagnostics go to stderr and are flushed before a non-zero exit, so usage errors and
/// setup/start refusals are visible even when stderr is a pipe.
async fn print_err_line(line : String) -> Unit {
  @stdio.stderr.write(@utf8.encode(line + "\n"))
  @io.BinaryWriter::flush_partial_data(@stdio.stderr)
}

///|
fn opt(value : String?, fallback : String) -> String {
  match value {
    Some(text) => text
    None => fallback
  }
}

///|
/// The startup banner: enough for an operator to see where state lives, how the
/// caller is authenticated and what (if anything) can start sessions. It never
/// prints the token or a provider key.
async fn print_banner(config : @core.Config, actual : String) -> Unit {
  print_line("limes-console listening on http://\{actual}")
  print_line("  home:     \{config.home}")
  print_line("  sessions: \{@core.join_path(config.home, "sessions")}")
  if @fs.kind(config.ui_dist) is Directory {
    print_line("  ui:       \{config.ui_dist} (served at /)")
  } else {
    print_line("  ui:       \{config.ui_dist} (not built; / says how)")
  }
  print_line(
    "  auth:     bearer token required for everything except /api/health (operator \{@core.debug_quote(config.auth.token_user)})",
  )
  if config.max_sessions_per_owner > 0 {
    print_line(
      "  quota:    \{config.max_sessions_per_owner} active session(s) per owner",
    )
  }
  if config.max_spend_usd_per_owner > 0.0 {
    print_line(
      "  spend:    $\{config.max_spend_usd_per_owner} per owner, from \{config.audit_file}",
    )
  }
  match config.launcher.backend {
    @core.LauncherBackend::NoLauncher =>
      print_line("  launcher: none (read-only; POST /api/sessions answers 501)")
    @core.LauncherBackend::Local =>
      print_line(
        "  launcher: local (\{config.launcher.command}; runtime \{config.launcher.profile.as_str()}; image \{config.launcher.image})",
      )
    @core.LauncherBackend::KiriSocket =>
      print_line(
        "  launcher: kiri-socket (Docker API at \{config.launcher.socket_path.unwrap_or("/var/run/docker.sock")}; host state \{config.launcher.host_home.unwrap_or("<unset>")}; image \{config.launcher.image})",
      )
    @core.LauncherBackend::K8s =>
      print_line(
        "  launcher: k8s (\{config.launcher.command}; image \{config.launcher.image}; namespace \{opt(config.launcher.namespace, "the current context")}; key from \{if config.launcher.key_secret is Some(_) { "a Secret reference" } else { "the key file, inlined into the Pod spec" }})",
      )
  }
  if config.retention_days > 0 {
    print_line(
      "  retention: \{config.retention_days} day(s); pruning ephemeral/ workspace copies now and every 6 hours",
    )
  }
  if !config.listen.is_loopback() {
    eprintln(
      "limes-console: warning: listening on a non-loopback address; the console has no TLS, so put it behind a TLS-terminating proxy or a private network",
    )
  }
}

///|
/// The shared serve path for `serve` and `start`: build the launcher from the config,
/// bind, print the banner, optionally announce the URL/token and open the browser, then
/// serve with the retention task and the SIGINT/SIGTERM watcher. The listener is bound
/// before anything is printed or opened, so port 0 works.
async fn serve_config(
  config : @core.Config,
  announcement : StartAnnouncement?,
) -> Unit {
  let launcher = match
    @launcher.launcher_from_config(
      @server.launcher_settings_from(config),
      config.home,
    ) {
    Ok(launcher) => launcher
    Err(error) => {
      fail(error)
      return
    }
  }
  let app = @server.build_app_with_config(config, launcher)
  defer app.close()
  let retention_home = config.home
  let retention_days = config.retention_days
  let requested = config.listen.to_string()
  let start_mode = announcement is Some(_)
  let server = @server.listen(config.listen.host, config.listen.port) catch {
    error => {
      let change = if start_mode {
        "Change the stored address with `limes-console setup --listen 127.0.0.1:18991` (it rewrites config.json), for example:\n\n    limes-console setup --listen 127.0.0.1:18991"
      } else {
        "Change the address with LIMES_CONSOLE_LISTEN, for example:\n\n    export LIMES_CONSOLE_LISTEN=127.0.0.1:18991"
      }
      fail(
        "could not listen on \{requested}: \{error.to_string()}\n\n\{change}\n\nThe console has no TLS and one shared token, so loopback (or a TLS-terminating proxy in front) is the deployment it is built for.",
      )
      return
    }
  }
  let actual = server.local_addr().to_string()
  print_banner(config, actual) catch {
    _ => ()
  }
  match announcement {
    Some(info) => {
      let url = "http://" + actual + "/"
      try {
        print_line("limes-console: open " + url)
        print_line(
          "limes-console: console token (shown once, not saved): " + info.token,
        )
      } catch {
        _ => ()
      }
      if info.open_browser {
        open_browser(url) catch {
          _ => ()
        }
      }
    }
    None => ()
  }
  @async.with_task_group(group => {
    // Retention runs in the background, like the Rust console: once now and then
    // every six hours. It only ever touches $LIMES_HOME/ephemeral/, never sessions/.
    if retention_days > 0 {
      group.spawn_bg(async fn() {
        @core.run_periodically(retention_home, retention_days)
      })
    }
    group.spawn_bg(async fn() {
      while true {
        @async.sleep(100)
        if limes_console_shutdown_requested() != 0 {
          group.return_immediately()
        }
      }
    })
    app.serve(server)
  })
  print_line("limes-console: stopped") catch {
    _ => ()
  }
}

///|
/// The console process. No arguments (or `serve`) keeps the env-driven serve mode;
/// `setup` and `start` are the local-first path; help/version exit 0 and usage errors
/// exit 2.
async fn main {
  limes_console_install_shutdown_signals()
  // The runtime's own signal handler is disabled here: this process uses its
  // small shutdown shim above, which reliably turns SIGTERM into cancellation
  // of the serving task group (see shutdown.c for why).
  @signal.set_global_cancellation_signals([])
  match parse_cli(@env.args()) {
    CliAction::Serve => {
      let config = match @core.Config::from_env() {
        Ok(config) => config
        Err(error) => {
          fail(error)
          return
        }
      }
      serve_config(config, None)
    }
    CliAction::Setup(options) =>
      match run_setup(options) {
        Ok(_) => ()
        Err(error) => fail(error)
      }
    CliAction::Start(options) =>
      match run_start(options) {
        Ok(_) => ()
        Err(error) => fail(error)
      }
    CliAction::Help(topic) => print_line(usage_text(topic)) catch { _ => () }
    CliAction::Version => print_line(version_text()) catch { _ => () }
    CliAction::UsageError(topic, message) => {
      try {
        print_err_line("limes-console: " + message)
        print_err_line(usage_text(topic))
      } catch {
        _ => ()
      }
      @env.exit(2)
    }
  }
}
