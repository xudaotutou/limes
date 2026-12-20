// Black-box tests for console/core configuration: every LIMES_* variable's default and
// refusal, the single token identity, the launcher rules, quotas, retention and the home
// rule. Ported from the Rust config.rs tests, with the ~/.limes home rule from the rewrite
// decisions.

///|
test "config: an unset token fails closed with instructions" {
  let error = must_fail([])
  assert_eq(error.contains(@core.TOKEN_VAR), true)
  assert_eq(error.contains("openssl rand"), true)
  assert_eq(error.contains("/api/health"), true)
}

///|
test "config: a blank token fails closed" {
  for blank in ["", "   ", "\n\t"] {
    let error = must_fail([(@core.TOKEN_VAR, blank)])
    assert_eq(error.contains(@core.TOKEN_VAR), true)
  }
}

///|
test "config: token edges are trimmed but interior whitespace is refused" {
  let error = must_fail([(@core.TOKEN_VAR, "two words")])
  assert_eq(error.contains("whitespace"), true)
  // A newline dragged along by $(cat token) is trimmed, not rejected.
  let config = must_ok([(@core.TOKEN_VAR, "  s3cret-token\n")], None)
  assert_eq(config.auth.token, "s3cret-token")
}

///|
test "config: the listener defaults to loopback and is overridable" {
  let config = must_ok([(@core.TOKEN_VAR, "t")], None)
  assert_eq(config.listen.to_string(), @core.DEFAULT_LISTEN)
  assert_eq(config.listen.is_loopback(), true)

  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, "0.0.0.0:9000")],
    None,
  )
  assert_eq(config.listen.to_string(), "0.0.0.0:9000")
  assert_eq(config.listen.is_loopback(), false)

  // An empty value means the default, not "any interface".
  let config = must_ok([(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, " ")], None)
  assert_eq(config.listen.to_string(), @core.DEFAULT_LISTEN)
}

///|
test "config: an invalid listener fails with the variable name in the message" {
  let error = must_fail([
    (@core.TOKEN_VAR, "t"),
    (@core.LISTEN_VAR, "localhost:18991"),
  ])
  assert_eq(error.contains(@core.LISTEN_VAR), true)
  assert_eq(error.contains("127.0.0.1:18991"), true)
  // Every malformed shape is refused rather than half-parsed.
  for
    bad in [
      "::1:18991", "127.000.000.001:80", "127.0.0.1:99999", "1.2.3.4", ":80", "[fe80::1%25eth0]:80",
      "[127.0.0.1]:80",
    ] {
    let error = must_fail([(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, bad)])
    if !error.contains(@core.LISTEN_VAR) {
      fail("bad listener " + bad + " must name the variable: " + error)
    }
  }
}

///|
test "config: IPv6 listeners are canonicalised and loopback is IPv4 127/8 or ::1" {
  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, "[::1]:18991")],
    None,
  )
  assert_eq(config.listen.to_string(), "[::1]:18991")
  assert_eq(config.listen.is_loopback(), true)

  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, "[0:0:0:0:0:0:0:1]:18991")],
    None,
  )
  assert_eq(config.listen.to_string(), "[::1]:18991")

  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, "127.0.0.2:80")],
    None,
  )
  assert_eq(config.listen.is_loopback(), true)

  // An IPv4-mapped IPv6 address is not loopback, as in Rust.
  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, "[::ffff:127.0.0.1]:80")],
    None,
  )
  assert_eq(config.listen.to_string(), "[::ffff:127.0.0.1]:80")
  assert_eq(config.listen.is_loopback(), false)

  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LISTEN_VAR, "[1:0:0:2:0:0:0:3]:80")],
    None,
  )
  assert_eq(config.listen.to_string(), "[1:0:0:2::3]:80")
}

///|
test "config: home is LIMES_HOME else HOME/.limes, and ui_dist defaults to build/ui" {
  // No LIMES_HOME and no HOME: relative .limes (the last-resort fallback).
  let config = must_ok([(@core.TOKEN_VAR, "t")], None)
  assert_eq(config.home, ".limes")
  assert_eq(config.ui_dist, "build/ui")
  assert_eq(config.audit_file, ".limes/audit/usage.jsonl")

  // HOME is honoured: the project rule is ~/.limes, not ./.limes.
  let with_home = [(@core.TOKEN_VAR, "t"), ("HOME", "/home/alice")]
  let config = must_ok(with_home, None)
  assert_eq(config.home, "/home/alice/.limes")
  assert_eq(config.audit_file, "/home/alice/.limes/audit/usage.jsonl")

  // A trailing slash on HOME does not double the separator.
  let config = must_ok([(@core.TOKEN_VAR, "t"), ("HOME", "/home/alice/")], None)
  assert_eq(config.home, "/home/alice/.limes")

  // Whitespace-only HOME is unset.
  let config = must_ok([(@core.TOKEN_VAR, "t"), ("HOME", "  ")], None)
  assert_eq(config.home, ".limes")

  // LIMES_HOME wins over HOME, and edges are trimmed.
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      ("HOME", "/home/alice"),
      (@core.HOME_VAR, "  /state  "),
      (@core.UI_DIST_VAR, " /srv/ui "),
    ],
    None,
  )
  assert_eq(config.home, "/state")
  assert_eq(config.ui_dist, "/srv/ui")
  assert_eq(config.audit_file, "/state/audit/usage.jsonl")

  // A whitespace-only LIMES_HOME falls back to HOME.
  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), ("HOME", "/home/alice"), (@core.HOME_VAR, "   ")],
    None,
  )
  assert_eq(config.home, "/home/alice/.limes")

  // An explicit home override (used by fixtures) wins over both.
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      ("HOME", "/home/alice"),
      (@core.HOME_VAR, "/state"),
    ],
    Some("/fixture/home"),
  )
  assert_eq(config.home, "/fixture/home")
  assert_eq(config.audit_file, "/fixture/home/audit/usage.jsonl")
}

///|
test "config: the launcher defaults to none" {
  let config = must_ok([(@core.TOKEN_VAR, "t")], None)
  assert_eq(config.launcher.backend is @core.LauncherBackend::NoLauncher, true)
  assert_eq(config.launcher.backend.as_str(), "none")
  assert_eq(config.launcher.command, @core.DEFAULT_LAUNCHER_CMD)
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Podman, true)
  assert_eq(config.launcher.image, @core.DEFAULT_LAUNCHER_IMAGE)
  assert_eq(config.launcher.provider_key_file, None)
  assert_eq(config.launcher.user, @core.DEFAULT_LAUNCHER_USER)
  assert_eq(config.launcher.selinux is @core.SelinuxMode::Auto, true)
  assert_eq(config.launcher.pull is @core.PullPolicy::IfMissing, true)

  // An empty value means the default, not "start local sessions".
  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LAUNCHER_VAR, "  ")],
    None,
  )
  assert_eq(config.launcher.backend is @core.LauncherBackend::NoLauncher, true)
}

///|
test "config: local parses its command, image and key file" {
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, " LOCAL "),
      (@core.LAUNCHER_CMD_VAR, " /usr/local/bin/podman "),
      (@core.LAUNCHER_IMAGE_VAR, " limes:test "),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key\n"),
    ],
    None,
  )
  assert_eq(config.launcher.backend is @core.LauncherBackend::Local, true)
  assert_eq(config.launcher.backend.as_str(), "local")
  assert_eq(config.launcher.command, "/usr/local/bin/podman")
  assert_eq(config.launcher.image, "limes:test")
  assert_eq(config.launcher.provider_key_file, Some("/run/secrets/key"))
}

///|
test "config: local without a key file fails closed" {
  let error = must_fail([(@core.TOKEN_VAR, "t"), (@core.LAUNCHER_VAR, "local")])
  assert_eq(error.contains(@core.PROVIDER_KEY_FILE_VAR), true)
  // It must say the agent never receives the key.
  assert_eq(error.contains("never"), true)
}

///|
test "config: an unknown launcher names the variable and the allowed values" {
  let error = must_fail([(@core.TOKEN_VAR, "t"), (@core.LAUNCHER_VAR, "nomad")])
  assert_eq(error.contains(@core.LAUNCHER_VAR), true)
  assert_eq(error.contains("none"), true)
  assert_eq(error.contains("local"), true)
  assert_eq(error.contains("k8s"), true)
  assert_eq(error.contains("kiri"), true)
  assert_eq(error.contains("docker"), true)
  assert_eq(error.contains("podman"), true)
  assert_eq(error.contains("socket"), true)
}

///|
test "config: kiri and docker are local aliases with their runtime profile" {
  // kiri: backend local, profile kiri, default command kiri, still needs the key file.
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, " KIRI "),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(config.launcher.backend is @core.LauncherBackend::Local, true)
  assert_eq(config.launcher.backend.as_str(), "local")
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Kiri, true)
  assert_eq(config.launcher.profile.as_str(), "kiri")
  assert_eq(config.launcher.command, "kiri")

  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "docker"),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(config.launcher.backend is @core.LauncherBackend::Local, true)
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Docker, true)
  assert_eq(config.launcher.command, "docker")

  // The alias is still local: the local provider-key requirement is enforced.
  let error = must_fail([(@core.TOKEN_VAR, "t"), (@core.LAUNCHER_VAR, "kiri")])
  assert_eq(error.contains(@core.PROVIDER_KEY_FILE_VAR), true)
  let error = must_fail([(@core.TOKEN_VAR, "t"), (@core.LAUNCHER_VAR, "docker")])
  assert_eq(error.contains(@core.PROVIDER_KEY_FILE_VAR), true)

  // An explicit command overrides the alias's default command, but the alias still selects
  // the profile (mirroring console/launcher's parser).
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "docker"),
      (@core.LAUNCHER_CMD_VAR, "/usr/local/bin/podman"),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(config.launcher.command, "/usr/local/bin/podman")
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Docker, true)

  // socket is a distinct backend: it uses the Docker Engine API on a socket and needs
  // the host-visible state root for bind-mount sources. `kiri-socket` is its alias.
  let socket_config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "socket"),
      (@core.PROVIDER_KEY_FILE_VAR, "/config/provider.key"),
      (@core.LAUNCHER_SOCKET_VAR, "/run/docker.sock"),
      (@core.LAUNCHER_HOST_HOME_VAR, "/host/state"),
    ],
    None,
  )
  assert_eq(
    socket_config.launcher.backend is @core.LauncherBackend::Socket,
    true,
  )
  assert_eq(socket_config.launcher.backend.as_str(), "socket")
  // The socket backend defaults to the Kiri profile for backwards compatibility.
  assert_eq(socket_config.launcher.profile is @core.RuntimeProfile::Kiri, true)
  assert_eq(socket_config.launcher.socket_path, Some("/run/docker.sock"))
  assert_eq(socket_config.launcher.host_home, Some("/host/state"))
  let socket_alias_config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "kiri-socket"),
      (@core.PROVIDER_KEY_FILE_VAR, "/config/provider.key"),
      (@core.LAUNCHER_HOST_HOME_VAR, "/host/state"),
    ],
    None,
  )
  assert_eq(
    socket_alias_config.launcher.backend is @core.LauncherBackend::Socket,
    true,
  )
  assert_eq(
    socket_alias_config.launcher.profile is @core.RuntimeProfile::Kiri,
    true,
  )
  let socket_error = must_fail([
    (@core.TOKEN_VAR, "t"),
    (@core.LAUNCHER_VAR, "socket"),
  ])
  assert_eq(socket_error.contains(@core.PROVIDER_KEY_FILE_VAR), true)
  let socket_home_error = must_fail([
    (@core.TOKEN_VAR, "t"),
    (@core.LAUNCHER_VAR, "socket"),
    (@core.PROVIDER_KEY_FILE_VAR, "/config/provider.key"),
  ])
  assert_eq(socket_home_error.contains(@core.LAUNCHER_HOST_HOME_VAR), true)
  // LIMES_LAUNCHER_PROFILE selects the socket runtime profile; all three are accepted.
  let podman_socket = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "socket"),
      (@core.PROVIDER_KEY_FILE_VAR, "/config/provider.key"),
      (@core.LAUNCHER_HOST_HOME_VAR, "/host/state"),
      (@core.LAUNCHER_PROFILE_VAR, " Podman "),
    ],
    None,
  )
  assert_eq(
    podman_socket.launcher.profile is @core.RuntimeProfile::Podman,
    true,
  )
  for
    pair in [
      ("docker", @core.RuntimeProfile::Docker),
      ("kiri", @core.RuntimeProfile::Kiri),
    ] {
    let (name, expected) = pair
    let parsed = must_ok(
      [
        (@core.TOKEN_VAR, "t"),
        (@core.LAUNCHER_VAR, "kiri-socket"),
        (@core.PROVIDER_KEY_FILE_VAR, "/config/provider.key"),
        (@core.LAUNCHER_HOST_HOME_VAR, "/host/state"),
        (@core.LAUNCHER_PROFILE_VAR, name),
      ],
      None,
    )
    assert_eq(parsed.launcher.profile, expected)
  }
  let bad_profile = must_fail([
    (@core.TOKEN_VAR, "t"),
    (@core.LAUNCHER_VAR, "socket"),
    (@core.PROVIDER_KEY_FILE_VAR, "/config/provider.key"),
    (@core.LAUNCHER_HOST_HOME_VAR, "/host/state"),
    (@core.LAUNCHER_PROFILE_VAR, "lxc"),
  ])
  assert_eq(bad_profile.contains(@core.LAUNCHER_PROFILE_VAR), true)
  assert_eq(bad_profile.contains("lxc"), true)
  // The legacy local aliases include `podman`.
  let podman_alias = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "podman"),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(podman_alias.launcher.backend is @core.LauncherBackend::Local, true)
  assert_eq(podman_alias.launcher.profile is @core.RuntimeProfile::Podman, true)
  assert_eq(podman_alias.launcher.command, "podman")
  // Explicit LIMES_LAUNCHER_PROFILE wins over the local command/alias derivation.
  let local_with_profile = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "local"),
      (@core.LAUNCHER_CMD_VAR, "/usr/bin/docker"),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
      (@core.LAUNCHER_PROFILE_VAR, "podman"),
    ],
    None,
  )
  assert_eq(
    local_with_profile.launcher.profile is @core.RuntimeProfile::Podman,
    true,
  )
  assert_eq(local_with_profile.launcher.command, "/usr/bin/docker")

  // LIMES_LAUNCHER=local derives the profile from the command basename (either host's
  // separators, with a trailing .exe stripped); unknown names use the podman shape.
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "local"),
      (@core.LAUNCHER_CMD_VAR, "C:\\tools\\docker.exe"),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(config.launcher.command, "C:\\tools\\docker.exe")
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Docker, true)

  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "local"),
      (@core.LAUNCHER_CMD_VAR, "/opt/bin/kiri"),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Kiri, true)

  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "local"),
      (@core.LAUNCHER_CMD_VAR, "/usr/local/bin/nvidia-container-toolkit"),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Podman, true)
  assert_eq(config.launcher.command, "/usr/local/bin/nvidia-container-toolkit")

  // k8s and none keep the podman profile regardless of the command.
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "k8s"),
      (@core.LAUNCHER_CMD_VAR, "docker"),
      (@core.LAUNCHER_KEY_SECRET_VAR, "limes-credentials"),
    ],
    None,
  )
  assert_eq(config.launcher.profile is @core.RuntimeProfile::Podman, true)
  assert_eq(config.launcher.command, "docker")
}

///|
test "config: launcher user, selinux and pull defaults and validation" {
  let base = [
    (@core.TOKEN_VAR, "t"),
    (@core.LAUNCHER_VAR, "local"),
    (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
  ]
  let config = must_ok(base, None)
  assert_eq(config.launcher.user, "1000:1000")
  assert_eq(config.launcher.selinux is @core.SelinuxMode::Auto, true)
  assert_eq(config.launcher.pull is @core.PullPolicy::IfMissing, true)

  let config = must_ok(
    base +
    [
      (@core.LAUNCHER_USER_VAR, " 0:0 "),
      (@core.LAUNCHER_SELINUX_VAR, "on"),
      (@core.LAUNCHER_PULL_VAR, "always"),
    ],
    None,
  )
  assert_eq(config.launcher.user, "0:0")
  assert_eq(config.launcher.selinux is @core.SelinuxMode::On, true)
  assert_eq(config.launcher.selinux.as_str(), "on")
  assert_eq(config.launcher.pull is @core.PullPolicy::Always, true)
  assert_eq(config.launcher.pull.as_str(), "always")

  // SELINUX and PULL are trimmed and case-insensitive, like launcher's from_name; the pull
  // policy accepts its documented aliases.
  let config = must_ok(
    base +
    [(@core.LAUNCHER_SELINUX_VAR, " OFF "), (@core.LAUNCHER_PULL_VAR, "Never")],
    None,
  )
  assert_eq(config.launcher.selinux is @core.SelinuxMode::Off, true)
  assert_eq(config.launcher.pull is @core.PullPolicy::Never, true)
  for alias in ["auto", "missing", "if-missing", "ifmissing", " AUTO "] {
    let config = must_ok(base + [(@core.LAUNCHER_PULL_VAR, alias)], None)
    assert_eq(config.launcher.pull is @core.PullPolicy::IfMissing, true)
  }

  // A user spec is one token: no whitespace, no control characters, at most 128 bytes.
  for bad in ["1000 1000", "1000\t1000", "1000\n1000", "1000:1000 extra"] {
    let error = must_fail(base + [(@core.LAUNCHER_USER_VAR, bad)])
    assert_eq(error.contains(@core.LAUNCHER_USER_VAR), true)
    assert_eq(error.contains("without spaces or control characters"), true)
  }
  let error = must_fail(base + [(@core.LAUNCHER_USER_VAR, "1".repeat(129))])
  assert_eq(error.contains(@core.LAUNCHER_USER_VAR), true)
  assert_eq(error.contains("too long"), true)

  // selinux / pull refuse unknown values and name the variable and the allowed values.
  let error = must_fail(base + [(@core.LAUNCHER_SELINUX_VAR, "disabled")])
  assert_eq(error.contains(@core.LAUNCHER_SELINUX_VAR), true)
  assert_eq(error.contains("auto"), true)
  assert_eq(error.contains("on"), true)
  assert_eq(error.contains("off"), true)
  let error = must_fail(base + [(@core.LAUNCHER_PULL_VAR, "sometimes")])
  assert_eq(error.contains(@core.LAUNCHER_PULL_VAR), true)
  assert_eq(error.contains("always"), true)
  assert_eq(error.contains("never"), true)

  // The profile helpers themselves.
  assert_eq(
    @core.RuntimeProfile::from_name(" KIRI ")
    is Some(@core.RuntimeProfile::Kiri),
    true,
  )
  assert_eq(@core.RuntimeProfile::from_name("nope"), None)
  assert_eq(
    @core.profile_from_command("/usr/bin/docker"),
    @core.RuntimeProfile::Docker,
  )
  assert_eq(@core.profile_from_command("kiri.exe"), @core.RuntimeProfile::Kiri)
  assert_eq(@core.profile_from_command("podman"), @core.RuntimeProfile::Podman)
}

///|
test "config: k8s parses its defaults" {
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, " K8S "),
      (@core.PROVIDER_KEY_FILE_VAR, "/run/secrets/key"),
    ],
    None,
  )
  assert_eq(config.launcher.backend is @core.LauncherBackend::K8s, true)
  assert_eq(config.launcher.command, @core.DEFAULT_KUBECTL_CMD)
  assert_eq(config.launcher.image, @core.DEFAULT_LAUNCHER_IMAGE)
  assert_eq(config.launcher.image_pull_policy, @core.DEFAULT_PULL_POLICY)
  assert_eq(config.launcher.cpu_request, @core.DEFAULT_CPU_REQUEST)
  assert_eq(config.launcher.cpu_limit, @core.DEFAULT_CPU_LIMIT)
  assert_eq(config.launcher.memory_request, @core.DEFAULT_MEMORY_REQUEST)
  assert_eq(config.launcher.memory_limit, @core.DEFAULT_MEMORY_LIMIT)
  assert_eq(config.launcher.namespace, None)
  assert_eq(config.launcher.key_secret, None)
  assert_eq(config.launcher.skills_config_map, None)
  assert_eq(config.launcher.mcp_config_map, None)
  assert_eq(config.launcher.state_pvc, None)
  assert_eq(config.launcher.audit_pvc, None)
  assert_eq(config.launcher.human_pvc, None)
}

///|
test "config: k8s parses the secret, namespace and resource knobs" {
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "k8s"),
      (@core.LAUNCHER_CMD_VAR, "/usr/local/bin/kubectl"),
      (@core.LAUNCHER_IMAGE_VAR, "limes:test"),
      (@core.LAUNCHER_KEY_SECRET_VAR, "limes-credentials"),
      (@core.LAUNCHER_NAMESPACE_VAR, "sessions"),
      (@core.LAUNCHER_PULL_POLICY_VAR, "Always"),
      (@core.LAUNCHER_CPU_REQUEST_VAR, "100m"),
      (@core.LAUNCHER_CPU_LIMIT_VAR, "1"),
      (@core.LAUNCHER_MEMORY_REQUEST_VAR, "64Mi"),
      (@core.LAUNCHER_MEMORY_LIMIT_VAR, "512Mi"),
      (@core.LAUNCHER_SKILLS_CONFIGMAP_VAR, "limes-skills"),
      (@core.LAUNCHER_MCP_CONFIGMAP_VAR, "limes-mcp"),
      (@core.LAUNCHER_STATE_PVC_VAR, "limes-state"),
      (@core.LAUNCHER_AUDIT_PVC_VAR, "limes-audit"),
      (@core.LAUNCHER_HUMAN_PVC_VAR, "limes-human"),
    ],
    None,
  )
  assert_eq(config.launcher.command, "/usr/local/bin/kubectl")
  assert_eq(config.launcher.image, "limes:test")
  assert_eq(config.launcher.key_secret, Some("limes-credentials"))
  assert_eq(config.launcher.namespace, Some("sessions"))
  assert_eq(config.launcher.image_pull_policy, "Always")
  assert_eq(config.launcher.cpu_request, "100m")
  assert_eq(config.launcher.cpu_limit, "1")
  assert_eq(config.launcher.memory_request, "64Mi")
  assert_eq(config.launcher.memory_limit, "512Mi")
  assert_eq(config.launcher.skills_config_map, Some("limes-skills"))
  assert_eq(config.launcher.mcp_config_map, Some("limes-mcp"))
  assert_eq(config.launcher.state_pvc, Some("limes-state"))
  assert_eq(config.launcher.audit_pvc, Some("limes-audit"))
  assert_eq(config.launcher.human_pvc, Some("limes-human"))
}

///|
test "config: k8s without any key source fails closed" {
  let error = must_fail([(@core.TOKEN_VAR, "t"), (@core.LAUNCHER_VAR, "k8s")])
  assert_eq(error.contains(@core.PROVIDER_KEY_FILE_VAR), true)
  assert_eq(error.contains(@core.LAUNCHER_KEY_SECRET_VAR), true)
  assert_eq(error.contains("agent container never receives it"), true)
}

///|
test "config: human_pvc is optional, trimmed and defaults to none" {
  let config = must_ok([(@core.TOKEN_VAR, "t")], None)
  assert_eq(config.launcher.human_pvc, None)

  // Blank means unset, not a claim named "".
  let config = must_ok(
    [(@core.TOKEN_VAR, "t"), (@core.LAUNCHER_HUMAN_PVC_VAR, "  \n")],
    None,
  )
  assert_eq(config.launcher.human_pvc, None)

  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_VAR, "k8s"),
      (@core.LAUNCHER_KEY_SECRET_VAR, "limes-credentials"),
      (@core.LAUNCHER_HUMAN_PVC_VAR, " limes-human\n"),
    ],
    None,
  )
  assert_eq(config.launcher.human_pvc, Some("limes-human"))
}

///|
test "config: the launcher api override is optional, trimmed and validated" {
  // Unset is absent, not an invented default: the gateway image decides.
  let config = must_ok([(@core.TOKEN_VAR, "t")], None)
  assert_eq(config.launcher.api_base, None)
  assert_eq(config.launcher.api_style, None)
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_API_BASE_VAR, "   "),
      (@core.LAUNCHER_API_STYLE_VAR, "\n"),
    ],
    None,
  )
  assert_eq(config.launcher.api_base, None)
  assert_eq(config.launcher.api_style, None)

  // A base is passed through verbatim (edges trimmed); the style is one of three names.
  for style in ["openai", "anthropic", "auto"] {
    let config = must_ok(
      [
        (@core.TOKEN_VAR, "t"),
        (
          @core.LAUNCHER_API_BASE_VAR,
          " http://magpie.edge.svc.cluster.local:8080/v1 ",
        ),
        (@core.LAUNCHER_API_STYLE_VAR, " " + style + " "),
      ],
      None,
    )
    assert_eq(
      config.launcher.api_base,
      Some("http://magpie.edge.svc.cluster.local:8080/v1"),
    )
    assert_eq(config.launcher.api_style, Some(style))
  }

  // Anything else refuses startup, naming the variable and the allowed values. The
  // comparison is case-sensitive: OpenAI is a configuration mistake, not a synonym.
  for bad in ["OpenAI", "openai-compatible", "gemini", "open ai", "auto)"] {
    let error = must_fail([
      (@core.TOKEN_VAR, "t"),
      (@core.LAUNCHER_API_STYLE_VAR, bad),
    ])
    assert_eq(error.contains(@core.LAUNCHER_API_STYLE_VAR), true)
    assert_eq(error.contains("openai"), true)
    assert_eq(error.contains("anthropic"), true)
    assert_eq(error.contains("auto"), true)
  }
}

///|
test "config: the single token defaults to the operator label" {
  let config = must_ok([(@core.TOKEN_VAR, "s3cret")], None)
  assert_eq(config.auth.token, "s3cret")
  assert_eq(config.auth.token_user, @core.DEFAULT_TOKEN_USER)
  assert_eq(config.auth.token_user, "operator")
  assert_eq(config.max_sessions_per_owner, 0UL)
  assert_eq(config.max_spend_usd_per_owner, 0.0)
  assert_eq(config.retention_days, 0UL)

  // The operator label is configurable and its edges are trimmed.
  let config = must_ok(
    [(@core.TOKEN_VAR, "s3cret"), (@core.TOKEN_USER_VAR, " alice ")],
    None,
  )
  assert_eq(config.auth.token_user, "alice")

  // A blank label falls back to the default rather than naming an empty operator.
  for blank in ["", "   ", "\n\t"] {
    let config = must_ok(
      [(@core.TOKEN_VAR, "s3cret"), (@core.TOKEN_USER_VAR, blank)],
      None,
    )
    assert_eq(config.auth.token_user, @core.DEFAULT_TOKEN_USER)
  }

  // A malformed configured label is refused, naming the variable.
  let error = must_fail([
    (@core.TOKEN_VAR, "s3cret"),
    (@core.TOKEN_USER_VAR, "line\nbreak"),
  ])
  assert_eq(error.contains(@core.TOKEN_USER_VAR), true)
  assert_eq(error.contains("control characters"), true)

  let error = must_fail([
    (@core.TOKEN_VAR, "s3cret"),
    (@core.TOKEN_USER_VAR, "ü".repeat(65)),
  ])
  assert_eq(error.contains(@core.TOKEN_USER_VAR), true)
  assert_eq(error.contains("at most 128 bytes"), true)
}

///|
test "config: removed header and JWT variables are ignored, not errors" {
  // Malformed header names, short JWT secrets and the old mode selectors are all inert:
  // only LIMES_CONSOLE_TOKEN and LIMES_CONSOLE_TOKEN_USER are read.
  let pairs : Array[(String, String)] = [
    (@core.TOKEN_VAR, "s3cret"),
    (@core.TOKEN_USER_VAR, "alice"),
    ("LIMES_CONSOLE_AUTH", "header"),
    ("LIMES_CONSOLE_USER_HEADER", "X Forwarded User"),
    ("LIMES_CONSOLE_PROXY_SECRET", "proxy-s3cret"),
    ("LIMES_CONSOLE_PROXY_SECRET_HEADER", "X:Secret"),
    ("LIMES_CONSOLE_ADMIN_USER", "root"),
    ("LIMES_CONSOLE_ADMIN_ROLE", "operator"),
    ("LIMES_CONSOLE_JWT_SECRET", "short"),
    ("LIMES_CONSOLE_JWT_JWKS_FILE", "/etc/limes/jwks.pem"),
    ("LIMES_CONSOLE_JWT_ISSUER", "https://sso.example"),
    ("LIMES_CONSOLE_JWT_AUDIENCE", "console"),
  ]
  let config = must_ok(pairs, None)
  assert_eq(config.auth.token, "s3cret")
  assert_eq(config.auth.token_user, "alice")

  // The old modes that used to authenticate without a token still require the token.
  for mode in ["header", "jwt", "sso"] {
    let error = must_fail([
      ("LIMES_CONSOLE_AUTH", mode),
      ("LIMES_CONSOLE_JWT_SECRET", "0123456789abcdef0123456789abcdef"),
    ])
    assert_eq(error.contains(@core.TOKEN_VAR), true)
    assert_eq(error.contains("openssl rand"), true)
  }

  // A removed mode variable is not named in any refusal once the token is present.
  let config = must_ok(
    [(@core.TOKEN_VAR, "s3cret"), ("LIMES_CONSOLE_AUTH", "sso")],
    None,
  )
  assert_eq(config.auth.token, "s3cret")
  assert_eq(config.auth.token_user, @core.DEFAULT_TOKEN_USER)
}

///|
test "config: quotas and retention are off by default and parse their variables" {
  let config = must_ok([(@core.TOKEN_VAR, "t")], None)
  assert_eq(config.max_sessions_per_owner, 0UL)
  assert_eq(config.max_spend_usd_per_owner, 0.0)
  assert_eq(config.retention_days, 0UL)

  let config = must_ok(
    [
      (@core.TOKEN_VAR, "t"),
      (@core.MAX_SESSIONS_VAR, "3"),
      (@core.MAX_SPEND_VAR, "12.5"),
      (@core.RETENTION_DAYS_VAR, "30"),
      (@core.AUDIT_FILE_VAR, "/var/lib/limes/usage.jsonl"),
    ],
    None,
  )
  assert_eq(config.max_sessions_per_owner, 3UL)
  assert_eq(config.max_spend_usd_per_owner, 12.5)
  assert_eq(config.retention_days, 30UL)
  assert_eq(config.audit_file, "/var/lib/limes/usage.jsonl")

  for
    pair in [
      (@core.MAX_SESSIONS_VAR, "-1"),
      (@core.MAX_SESSIONS_VAR, "many"),
      (@core.RETENTION_DAYS_VAR, "1.5"),
      (@core.MAX_SPEND_VAR, "-0.01"),
      (@core.MAX_SPEND_VAR, "NaN"),
      (@core.MAX_SPEND_VAR, "inf"),
    ] {
    let error = must_fail([(@core.TOKEN_VAR, "t"), pair])
    if !error.contains(pair.0) {
      fail(pair.0 + "=" + pair.1 + " must name the variable: " + error)
    }
  }
}

///|
test "config: the display never prints the token" {
  let config = must_ok([(@core.TOKEN_VAR, "s3cret-token")], None)
  let shown = config.to_string()
  assert_eq(shown.contains("s3cret-token"), false)
  assert_eq(shown.contains("redacted"), true)

  // Removed secret variables are not part of the settings and never appear either.
  let config = must_ok(
    [
      (@core.TOKEN_VAR, "s3cret-token"),
      ("LIMES_CONSOLE_JWT_SECRET", "jwt-s3cret-0123456789abcdef012345"),
      ("LIMES_CONSOLE_PROXY_SECRET", "proxy-s3cret"),
    ],
    None,
  )
  let shown = config.to_string()
  assert_eq(shown.contains("s3cret-token"), false)
  assert_eq(shown.contains("jwt-s3cret"), false)
  assert_eq(shown.contains("proxy-s3cret"), false)
  assert_eq(shown.contains("redacted"), true)

  // Direct AuthSettings Show hides the token and prints the operator label.
  let settings = @core.AuthSettings::token_mode_for("s3cret-token", "alice")
  let shown = settings.to_string()
  assert_eq(shown.contains("s3cret-token"), false)
  assert_eq(shown.contains("redacted"), true)
  assert_eq(shown.contains("alice"), true)
  assert_eq(@core.AuthSettings::default().to_string().contains("<unset>"), true)
}

///|
test "config: AuthSettings constructors default to the operator label" {
  let defaults = @core.AuthSettings::default()
  assert_eq(defaults.token, "")
  assert_eq(defaults.token_user, @core.DEFAULT_TOKEN_USER)
  let token_only = @core.AuthSettings::token_mode("t")
  assert_eq(token_only.token, "t")
  assert_eq(token_only.token_user, @core.DEFAULT_TOKEN_USER)
  let named = @core.AuthSettings::token_mode_for("t", "alice")
  assert_eq(named.token, "t")
  assert_eq(named.token_user, "alice")
}
