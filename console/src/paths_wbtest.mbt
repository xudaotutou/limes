///|
/// Path, layout, UI discovery and browser-selection tests. Pure rules are tested for both
/// Unix and Windows; filesystem helpers run on the host platform with temp directories.

///|
fn expect_ok(result : Result[String, String]) -> String raise {
  match result {
    Ok(value) => value
    Err(error) => {
      fail("expected Ok, got error: \{error}")
      ""
    }
  }
}

///|
fn expect_err(result : Result[String, String], needle : String) -> Unit raise {
  match result {
    Ok(value) =>
      fail("expected an error containing \"\{needle}\", got Ok(\{value})")
    Err(error) =>
      check(
        error.contains(needle),
        "error should contain \"\{needle}\": \{error}",
      )
  }
}

///|
test "paths: home resolution on Unix and Windows" {
  let unix = env_map([("HOME", "/home/alice")])
  @debug.assert_eq(
    resolve_home_raw(env_get(unix), "linux"),
    "/home/alice/.limes",
  )
  let home_override = env_map([
    ("HOME", "/home/alice"),
    ("LIMES_HOME", "/state"),
  ])
  @debug.assert_eq(resolve_home_raw(env_get(home_override), "linux"), "/state")
  let blank = env_map([("HOME", "/home/alice"), ("LIMES_HOME", "  ")])
  @debug.assert_eq(
    resolve_home_raw(env_get(blank), "linux"),
    "/home/alice/.limes",
  )
  let none = env_map([])
  @debug.assert_eq(resolve_home_raw(env_get(none), "linux"), ".limes")

  let windows = env_map([("USERPROFILE", "C:\\Users\\bob")])
  @debug.assert_eq(
    resolve_home_raw(env_get(windows), "windows"),
    "C:\\Users\\bob\\.limes",
  )
  let win_override = env_map([
    ("USERPROFILE", "C:\\Users\\bob"),
    ("LIMES_HOME", "D:\\limes-home"),
  ])
  @debug.assert_eq(
    resolve_home_raw(env_get(win_override), "windows"),
    "D:\\limes-home",
  )
  @debug.assert_eq(resolve_home_raw(env_get(none), "windows"), ".limes")
}

///|
test "paths: config dir resolution precedence on Unix" {
  let env = env_map([("HOME", "/home/alice")])
  @debug.assert_eq(
    expect_ok(resolve_config_dir_raw(env_get(env), Some("/flag"), "linux")),
    "/flag",
  )
  let env_override = env_map([
    ("HOME", "/home/alice"),
    ("LIMES_CONSOLE_CONFIG_DIR", "/srv/limes-config"),
  ])
  @debug.assert_eq(
    expect_ok(resolve_config_dir_raw(env_get(env_override), None, "linux")),
    "/srv/limes-config",
  )
  // The flag wins over the environment.
  @debug.assert_eq(
    expect_ok(
      resolve_config_dir_raw(env_get(env_override), Some("/flag"), "linux"),
    ),
    "/flag",
  )
  @debug.assert_eq(
    expect_ok(resolve_config_dir_raw(env_get(env), None, "linux")),
    "/home/alice/.config/limes",
  )
  let blank_flag = resolve_config_dir_raw(env_get(env), Some("  "), "linux")
  expect_err(blank_flag, "--config-dir must not be empty")
  let no_home = resolve_config_dir_raw(env_get(env_map([])), None, "linux")
  expect_err(no_home, "LIMES_CONSOLE_CONFIG_DIR")
  expect_err(no_home, "HOME")
}

///|
test "paths: config dir resolution precedence on Windows" {
  let appdata = env_map([
    ("APPDATA", "C:\\Users\\bob\\AppData\\Roaming"),
    ("USERPROFILE", "C:\\Users\\bob"),
  ])
  @debug.assert_eq(
    expect_ok(resolve_config_dir_raw(env_get(appdata), None, "windows")),
    "C:\\Users\\bob\\AppData\\Roaming\\limes",
  )
  let profile = env_map([("USERPROFILE", "C:\\Users\\bob")])
  @debug.assert_eq(
    expect_ok(resolve_config_dir_raw(env_get(profile), None, "windows")),
    "C:\\Users\\bob\\.config\\limes",
  )
  let env_override = env_map([
    ("APPDATA", "C:\\Users\\bob\\AppData\\Roaming"),
    ("LIMES_CONSOLE_CONFIG_DIR", "D:\\limes\\config"),
  ])
  @debug.assert_eq(
    expect_ok(resolve_config_dir_raw(env_get(env_override), None, "windows")),
    "D:\\limes\\config",
  )
  expect_err(
    resolve_config_dir_raw(env_get(env_map([])), None, "windows"),
    "APPDATA",
  )
}

///|
test "paths: lexical normalization" {
  @debug.assert_eq(lexical_normalize("/a//b/./c/../d", "linux"), "/a/b/d")
  @debug.assert_eq(lexical_normalize("/../../a", "linux"), "/a")
  @debug.assert_eq(lexical_normalize("/", "linux"), "/")
  @debug.assert_eq(lexical_normalize("a/../b", "linux"), "b")
  @debug.assert_eq(lexical_normalize("../a", "linux"), "../a")
  @debug.assert_eq(lexical_normalize("a/../../b", "linux"), "../b")
  @debug.assert_eq(lexical_normalize("C:\\a\\..\\b", "windows"), "C:\\b")
  @debug.assert_eq(
    lexical_normalize("C:\\\\a\\\\.\\\\b", "windows"),
    "C:\\a\\b",
  )
  @debug.assert_eq(lexical_normalize("C:\\", "windows"), "C:\\")
}

///|
test "paths: absolute paths, parents and basenames" {
  @debug.assert_eq(is_absolute_path("/a/b", "linux"), true)
  @debug.assert_eq(is_absolute_path("a/b", "linux"), false)
  @debug.assert_eq(is_absolute_path("C:\\a", "windows"), true)
  @debug.assert_eq(is_absolute_path("C:/a", "windows"), true)
  @debug.assert_eq(is_absolute_path("C:a", "windows"), false)
  @debug.assert_eq(is_absolute_path("\\\\server\\share", "windows"), true)
  @debug.assert_eq(is_absolute_path("\\a", "windows"), true)
  @debug.assert_eq(parent_path_for("/a/b/c", "linux"), Some("/a/b"))
  @debug.assert_eq(parent_path_for("/a", "linux"), Some("/"))
  @debug.assert_eq(parent_path_for("/", "linux"), None)
  @debug.assert_eq(parent_path_for("C:\\a\\b", "windows"), Some("C:\\a"))
  @debug.assert_eq(parent_path_for("C:\\a", "windows"), Some("C:\\"))
  @debug.assert_eq(parent_path_for("C:\\", "windows"), None)
  @debug.assert_eq(basename_for("/a/b/c", "linux"), "c")
  @debug.assert_eq(basename_for("C:\\a\\b.exe", "windows"), "b.exe")
  @debug.assert_eq(basename_for("/a/b/", "linux"), "")
}

///|
test "paths: containment and the .config/limes vs .limes layout" {
  // The default layout on Unix: ~/.config/limes is NOT inside ~/.limes.
  let home = "/home/alice/.limes"
  let config_dir = "/home/alice/.config/limes"
  @debug.assert_eq(
    validate_config_layout(home, config_dir, "linux") is Ok(_),
    true,
  )
  // Same directory is rejected.
  match validate_config_layout(home, home, "linux") {
    Ok(_) => fail("config dir == home must be rejected")
    Err(error) => {
      check(error.contains("same directory"), error)
      check(error.contains(home), error)
    }
  }
  // Config dir inside home is rejected.
  match validate_config_layout(home, "/home/alice/.limes/config", "linux") {
    Ok(_) => fail("config dir inside home must be rejected")
    Err(error) => {
      check(error.contains("inside the console home"), error)
      check(error.contains("/home/alice/.limes/config"), error)
      check(error.contains("console secret store"), error)
    }
  }
  // Home inside the config dir is rejected too.
  match
    validate_config_layout(
      "/home/alice/.config/limes/home", config_dir, "linux",
    ) {
    Ok(_) => fail("home inside config dir must be rejected")
    Err(error) => check(error.contains("inside the config directory"), error)
  }
  // Lexical normalization applies before the check: .. cannot escape the rule.
  match
    validate_config_layout(home, "/home/alice/.limes/../.limes/config", "linux") {
    Ok(_) => fail("normalized config dir inside home must be rejected")
    Err(error) => check(error.contains("inside the console home"), error)
  }
  // Prefix boundaries: /home/alice/.limes2 is not inside /home/alice/.limes.
  @debug.assert_eq(
    validate_config_layout("/a/.limes", "/a/.limes2", "linux") is Ok(_),
    true,
  )
  @debug.assert_eq(path_within("/a/bc", "/a/b", "linux"), false)
  @debug.assert_eq(path_within("/a/b/c", "/a/b", "linux"), true)
  @debug.assert_eq(path_within("/a/b", "/a/b", "linux"), true)
  @debug.assert_eq(path_within("/a", "/", "linux"), true)
  @debug.assert_eq(is_same_path("/a/b/", "/a/./b", "linux"), true)
}

///|
test "paths: Windows containment is case-insensitive" {
  let home = "C:\\Users\\bob\\.limes"
  let config_dir = "C:\\Users\\Bob\\.config\\limes"
  @debug.assert_eq(
    validate_config_layout(home, config_dir, "windows") is Ok(_),
    true,
  )
  match validate_config_layout(home, "c:\\users\\bob\\.limes\\cfg", "windows") {
    Ok(_) => fail("case-insensitive config dir inside home must be rejected")
    Err(error) => check(error.contains("inside the console home"), error)
  }
  match validate_config_layout("C:\\Users\\Bob\\.limes", home, "windows") {
    Ok(_) => fail("case-insensitive same directory must be rejected")
    Err(error) => check(error.contains("same directory"), error)
  }
  @debug.assert_eq(
    validate_config_layout(
      "C:\\Users\\bob\\.limes", "D:\\limes\\config", "windows",
    )
    is Ok(_),
    true,
  )
}

///|
/// Linux-only: the guard is defined for `platform = "linux"`, and the host realpath check
/// resolves `/home/alice`, `/root` and `/tmp` differently on a Windows host.
#cfg(not(platform="windows"))
async test "paths: unsafe Linux state homes are refused; normal ~/.limes is allowed" {
  let alice = env_get(env_map([("HOME", "/home/alice")]))
  let root_user = env_get(env_map([("HOME", "/root")]))
  // The default layout keeps working.
  @debug.assert_eq(
    validate_state_home("/home/alice/.limes", alice, "/work", "linux") is Ok(_),
    true,
  )
  @debug.assert_eq(
    validate_state_home("/home/alice/.limes", alice, "/work", "windows")
    is Ok(_),
    true,
  )
  // $HOME itself is refused.
  for home in ["/home/alice", "/home/alice/"] {
    match validate_state_home(home, alice, "/work", "linux") {
      Ok(_) => fail("HOME itself must be refused: " + home)
      Err(error) => {
        check(error.contains("unsafe"), error)
        check(error.contains("HOME"), error)
      }
    }
  }
  // The filesystem root, /root and /tmp are refused unconditionally on Linux.
  for pair in [("/", "filesystem root"), ("/root", "/root"), ("/tmp", "/tmp")] {
    let (home, needle) = pair
    match validate_state_home(home, alice, "/work", "linux") {
      Ok(_) => fail("unsafe home must be refused: " + home)
      Err(error) => {
        check(error.contains("unsafe"), error)
        check(error.contains(needle), error)
        check(error.contains("~/.limes"), error)
      }
    }
  }
  // $HOME=/root with LIMES_HOME=/root names HOME (and /root is refused either way).
  match validate_state_home("/root", root_user, "/work", "linux") {
    Ok(_) => fail("/root must be refused")
    Err(error) => {
      check(error.contains("unsafe"), error)
      check(error.contains("HOME"), error)
    }
  }
  // A sibling directory under /tmp is not one of the refused directories.
  @debug.assert_eq(
    validate_state_home("/tmp/limes-state", alice, "/work", "linux") is Ok(_),
    true,
  )
}

///|
test "paths: browser selection and LIMES_NO_BROWSER" {
  @debug.assert_eq(should_open_browser(false, None), true)
  @debug.assert_eq(should_open_browser(true, None), false)
  @debug.assert_eq(should_open_browser(false, Some("1")), false)
  @debug.assert_eq(should_open_browser(false, Some("true")), false)
  @debug.assert_eq(should_open_browser(false, Some(" YES ")), false)
  @debug.assert_eq(should_open_browser(false, Some("on")), false)
  @debug.assert_eq(should_open_browser(false, Some("0")), true)
  @debug.assert_eq(should_open_browser(false, Some("")), true)
  @debug.assert_eq(should_open_browser(false, Some("no")), true)
  // The URL is the only argument and carries no token.
  let url = "http://127.0.0.1:18991/"
  @debug.assert_eq(browser_command("linux", url), ("xdg-open", [url]))
  @debug.assert_eq(browser_command("macos", url), ("open", [url]))
  @debug.assert_eq(
    browser_command("windows", url),
    ("cmd.exe", ["/C", "start", "", url]),
  )
}

///|
#cfg(not(platform="windows"))
async fn put_ui(dir : String) -> Unit {
  @fs.mkdir(dir, recursive=true, allow_existing=true)
  @fs.write_text(@launcher.join_path(dir, "index.html"), "<!doctype html>")
}

///|
#cfg(not(platform="windows"))
async fn file_mode(path : String) -> String {
  match
    @launcher.run_program(
      "sh",
      ["-c", "stat -c %a \"$1\"", "sh", path],
      @launcher.filtered_env(),
      None,
      None,
    ) {
    Ok(output) => output.stdout.trim().to_owned()
    Err(_) => ""
  }
}

///|
#cfg(not(platform="windows"))
async test "paths: UI discovery order and index.html requirement" {
  let root = @fs.tmpdir(prefix="limes-cli-ui-")
  let cwd = @launcher.join_path(root, "work")
  let exe_dir = @launcher.join_path(root, "install/bin")
  let exe_ui = @launcher.join_path(exe_dir, "ui")
  let share_ui = @launcher.join_path(root, "install/share/limes/ui")
  let parent_ui = @launcher.join_path(root, "install/ui")
  let build_ui = @launcher.join_path(cwd, "build/ui")
  @fs.mkdir(cwd, recursive=true, allow_existing=true)
  @fs.mkdir(exe_dir, recursive=true, allow_existing=true)
  // No UI anywhere: a clear error naming the candidates.
  match discover_ui_dist(cwd, exe_dir, None, None, "linux") {
    Ok(path) => fail("found a UI in an empty tree: \{path}")
    Err(error) => {
      check(error.contains("no built UI found"), error)
      check(error.contains("just ui"), error)
      check(error.contains(build_ui), error)
      check(error.contains(exe_ui), error)
      check(error.contains(share_ui), error)
      check(error.contains(parent_ui), error)
    }
  }
  // An empty directory named ui/ is not enough: index.html is required.
  @fs.mkdir(exe_ui, recursive=true, allow_existing=true)
  put_ui(parent_ui)
  match discover_ui_dist(cwd, exe_dir, None, None, "linux") {
    Ok(path) => @debug.assert_eq(path, parent_ui)
    Err(error) => fail("parent ui should be found: \{error}")
  }
  // Order: <exe>/ui, <exe>/../share/limes/ui, <exe>/../ui, then build/ui in cwd.
  put_ui(exe_ui)
  put_ui(share_ui)
  @debug.assert_eq(
    expect_ok(discover_ui_dist(cwd, exe_dir, None, None, "linux")),
    exe_ui,
  )
  @fs.remove(exe_ui, recursive=true, allow_missing=true)
  @debug.assert_eq(
    expect_ok(discover_ui_dist(cwd, exe_dir, None, None, "linux")),
    share_ui,
  )
  @fs.remove(share_ui, recursive=true, allow_missing=true)
  @debug.assert_eq(
    expect_ok(discover_ui_dist(cwd, exe_dir, None, None, "linux")),
    parent_ui,
  )
  put_ui(build_ui)
  @debug.assert_eq(
    expect_ok(discover_ui_dist(cwd, exe_dir, None, None, "linux")),
    build_ui,
  )
  // Explicit --ui-dist and LIMES_UI_DIST win, and an invalid value never falls back.
  match discover_ui_dist(cwd, exe_dir, Some(root), None, "linux") {
    Ok(path) => fail("explicit non-UI dir must fail, got \{path}")
    Err(error) => {
      check(error.contains("--ui-dist"), error)
      check(error.contains("index.html"), error)
      check(error.contains("just ui"), error)
    }
  }
  match discover_ui_dist(cwd, exe_dir, Some(share_ui), None, "linux") {
    Ok(path) => fail("removed explicit dir must fail, got \{path}")
    Err(error) => check(error.contains("--ui-dist"), error)
  }
  match discover_ui_dist(cwd, exe_dir, Some(parent_ui), None, "linux") {
    Ok(path) => @debug.assert_eq(path, parent_ui)
    Err(error) => fail("explicit valid ui must work: \{error}")
  }
  // LIMES_UI_DIST is validated too; empty means unset (fall back to the candidates).
  match discover_ui_dist(cwd, exe_dir, None, Some(root), "linux") {
    Ok(path) => fail("invalid LIMES_UI_DIST must fail, got \{path}")
    Err(error) => {
      check(error.contains("LIMES_UI_DIST"), error)
      check(error.contains("--ui-dist"), error)
    }
  }
  @debug.assert_eq(
    expect_ok(discover_ui_dist(cwd, exe_dir, None, Some("  "), "linux")),
    build_ui,
  )
  @debug.assert_eq(
    expect_ok(discover_ui_dist(cwd, exe_dir, None, Some(build_ui), "linux")),
    build_ui,
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "paths: resolve_path_for uses realpath for existing parts and lexical for the tail" {
  let root = @fs.tmpdir(prefix="limes-cli-resolve-")
  let real = @launcher.join_path(root, "real")
  let link = @launcher.join_path(root, "link")
  @fs.mkdir(real, recursive=true, allow_existing=true)
  let resolved = resolve_path_for(root, "missing/../child", "linux")
  @debug.assert_eq(resolved, @launcher.join_path(root, "child"))
  // A symlinked ancestor resolves to its target, so containment sees the real location.
  @fs.symlink(target=real, link, force_symlink=true)
  let through_link = resolve_path_for(root, "link/config", "linux")
  @debug.assert_eq(through_link, @launcher.join_path(real, "config"))
  // An existing file resolves through the symlink.
  @fs.write_text(@launcher.join_path(real, "config.json"), "x")
  let file_through_link = resolve_path_for(root, "link/config.json", "linux")
  @debug.assert_eq(file_through_link, @launcher.join_path(real, "config.json"))
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "paths: find_command_path searches PATH, the executable dir and explicit paths" {
  let root = @fs.tmpdir(prefix="limes-cli-which-")
  let bin = @launcher.join_path(root, "bin")
  let exe_dir = @launcher.join_path(root, "exe")
  @fs.mkdir(bin, recursive=true, allow_existing=true)
  @fs.mkdir(exe_dir, recursive=true, allow_existing=true)
  let kiri = @launcher.join_path(bin, "kiri")
  @fs.write_text(kiri, "#!/bin/sh\nexit 0\n")
  @fs.chmod(kiri, 0o755)
  let tool = @launcher.join_path(exe_dir, "tool")
  @fs.write_text(tool, "#!/bin/sh\nexit 0\n")
  @fs.chmod(tool, 0o755)
  let plain = @launcher.join_path(bin, "plain")
  @fs.write_text(plain, "not executable")
  @fs.chmod(plain, 0o644)
  let env = env_map([("PATH", bin)])
  let get = env_get(env)
  let expected_kiri = @fs.realpath(kiri) catch { _ => kiri }
  let expected_tool = @fs.realpath(tool) catch { _ => tool }
  @debug.assert_eq(
    find_command_path("kiri", root, exe_dir, get, "linux"),
    Some(expected_kiri),
  )
  @debug.assert_eq(
    find_command_path("tool", root, exe_dir, get, "linux"),
    Some(expected_tool),
  )
  @debug.assert_eq(
    find_command_path("plain", root, exe_dir, get, "linux"),
    None,
  )
  @debug.assert_eq(
    find_command_path("absent", root, exe_dir, get, "linux"),
    None,
  )
  // A path with a separator bypasses PATH.
  @debug.assert_eq(
    find_command_path(kiri, root, exe_dir, env_get(env_map([])), "linux"),
    Some(expected_kiri),
  )
  // A missing explicit path is None rather than a PATH lookup.
  @debug.assert_eq(
    find_command_path("./kiri", root, bin, env_get(env_map([])), "linux"),
    None,
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "paths: file_mode helper reads POSIX permissions" {
  let root = @fs.tmpdir(prefix="limes-cli-mode-")
  let file = @launcher.join_path(root, "f")
  @fs.write_text(file, "x")
  @fs.chmod(file, 0o600)
  @debug.assert_eq(file_mode(file), "600")
  @fs.chmod(file, 0o700)
  @debug.assert_eq(file_mode(file), "700")
  @fs.remove(root, recursive=true, allow_missing=true)
}
