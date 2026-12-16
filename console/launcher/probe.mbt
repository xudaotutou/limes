///|
/// Runtime probing shared by setup and start preflight: one explicit 10-second
/// timeout, Kiri version/info fallback, podman/docker version/info, and an image
/// inspect check. Never reads or logs the provider key.

///|
pub let probe_timeout_ms : Int32 = 10_000

///|
/// What one probe found. `ok` means the command ran, the engine is ready and (when an
/// image was checked) the image is present. `image_present` is None when no image was
/// requested. The probe never chooses a fallback runtime; an explicit profile is
/// reported back as given.
#derive(Eq, Debug)
pub(all) struct ProbeResult {
  ok : Bool
  profile : RuntimeProfile
  version : String
  engine_ready : Bool
  image_present : Bool?
  message : String
}

///|
pub fn ProbeResult::to_json(self : ProbeResult) -> Json {
  Json::object({
    "ok": Json::boolean(self.ok),
    "profile": Json::string(self.profile.as_str()),
    "version": Json::string(self.version),
    "engine_ready": Json::boolean(self.engine_ready),
    "image_present": match self.image_present {
      Some(value) => Json::boolean(value)
      None => Json::null()
    },
    "message": Json::string(self.message),
  })
}

///|
async fn probe_command(
  command : String,
  args : Array[String],
) -> Result[CommandOutput, String] {
  run_program(command, args, filtered_env(), None, None)
}

///|
fn probe_message(
  profile : RuntimeProfile,
  version : String,
  engine_ready : Bool,
  image_present : Bool?,
  image : String?,
  version_error : String,
  engine_error : String,
) -> String {
  let problems : Array[String] = []
  if version_error.length() > 0 {
    problems.push("version check failed: \{version_error}")
  }
  if !engine_ready {
    if engine_error.length() > 0 {
      problems.push("engine is not ready: \{engine_error}")
    } else {
      problems.push("engine is not ready")
    }
  }
  match image_present {
    Some(false) =>
      match image {
        Some(value) =>
          problems.push("image \{debug_quote(value)} is not present")
        None => ()
      }
    _ => ()
  }
  if problems.length() > 0 {
    let prefix = if version.length() > 0 {
      "\{profile.as_str()} \{version}: "
    } else {
      "\{profile.as_str()}: "
    }
    prefix + problems.join("; ")
  } else {
    let base = if version.length() > 0 {
      "\{profile.as_str()} \{version} ready"
    } else {
      "\{profile.as_str()} ready"
    }
    match image_present {
      Some(true) =>
        match image {
          Some(value) => base + "; image \{debug_quote(value)} present"
          None => base
        }
      _ => base
    }
  }
}

///|
async fn probe_inner(
  profile : RuntimeProfile,
  command : String,
  image : String?,
) -> ProbeResult {
  // 1. version. A command that cannot run at all ends the probe here.
  let version_output = match probe_command(command, ["version"]) {
    Ok(output) => output
    Err(error) =>
      return ProbeResult::{
        ok: false,
        profile,
        version: "",
        engine_ready: false,
        image_present: None,
        message: "\{profile.as_str()}: could not run \{debug_quote(command)}: \{error}",
      }
  }
  let version_ok = version_output.exit_code == 0
  let version = if version_ok {
    version_output.stdout.trim().to_owned()
  } else {
    ""
  }
  let version_error = if version_ok {
    ""
  } else {
    let stderr = version_output.stderr.trim().to_owned()
    let detail = if stderr.length() > 0 {
      tail(stderr, 500)
    } else {
      tail(version_output.stdout.trim().to_owned(), 500)
    }
    "exit \{version_output.exit_code}\{if detail.length() > 0 { ": " + detail } else { "" }}"
  }
  // 2. engine readiness. Kiri falls back from `info` to `engine status`.
  let info_args : Array[String] = ["info"]
  let mut engine_ready = false
  let mut engine_error = ""
  match probe_command(command, info_args) {
    Ok(output) =>
      if output.exit_code == 0 {
        engine_ready = true
      } else {
        let stderr = output.stderr.trim().to_owned()
        engine_error = if stderr.length() > 0 {
          tail(stderr, 500)
        } else {
          "exit \{output.exit_code}"
        }
      }
    Err(error) => engine_error = tail(error, 500)
  }
  if !engine_ready && profile is RuntimeProfile::Kiri {
    match probe_command(command, ["engine", "status"]) {
      Ok(output) =>
        if output.exit_code == 0 {
          engine_ready = true
          engine_error = ""
        } else {
          let stderr = output.stderr.trim().to_owned()
          engine_error = if stderr.length() > 0 {
            tail(stderr, 500)
          } else {
            "exit \{output.exit_code}"
          }
        }
      Err(error) => engine_error = tail(error, 500)
    }
  }
  // 3. image presence, only when an image was requested.
  let image_present : Bool? = match image {
    Some(value) if value.trim().length() > 0 =>
      match
        probe_command(command, image_inspect_arguments(value.trim().to_owned())) {
        Ok(output) => Some(output.exit_code == 0)
        Err(_) => Some(false)
      }
    _ => None
  }
  let ok = version_ok && engine_ready && image_present != Some(false)
  ProbeResult::{
    ok,
    profile,
    version,
    engine_ready,
    image_present,
    message: probe_message(
      profile, version, engine_ready, image_present, image, version_error, engine_error,
    ),
  }
}

///|
/// Probe one runtime with an explicit timeout (default 10 s). `image` is checked with
/// `<cmd> image inspect <image>`; pass None to skip the image check. The whole probe,
/// including every child, is bounded by `timeout_ms`.
pub async fn probe_runtime(
  profile : RuntimeProfile,
  command : String,
  image : String?,
  timeout_ms~ : Int32 = probe_timeout_ms,
) -> ProbeResult {
  @async.with_timeout(timeout_ms, () => probe_inner(profile, command, image)) catch {
    _ =>
      ProbeResult::{
        ok: false,
        profile,
        version: "",
        engine_ready: false,
        image_present: None,
        message: "probe timed out after \{timeout_ms}ms",
      }
  }
}

///|
/// Probe a `LauncherSettings`: its resolved profile, command and image. Setup and
/// start preflight should call this (or `probe_runtime` for an explicit runtime) so
/// there is one probe matrix.
pub async fn probe(
  settings : LauncherSettings,
  timeout_ms~ : Int32 = probe_timeout_ms,
) -> ProbeResult {
  probe_runtime(
    settings.profile,
    settings.command,
    Some(settings.image),
    timeout_ms~,
  )
}

///|
/// Pull `image` with the runtime command, bounded by the same probe timeout (10 s
/// by default). Setup calls this when the probe reports the image missing; start
/// preflight never pulls. Failures carry the runtime, the image and a bounded detail.
pub async fn pull_runtime_image(
  profile : RuntimeProfile,
  command : String,
  image : String,
  timeout_ms~ : Int32 = probe_timeout_ms,
) -> Result[Unit, String] {
  let args = image_pull_arguments(image)
  let outcome = @async.with_timeout(timeout_ms, () => {
    probe_command(command, args)
  }) catch {
    _ =>
      return Err(
        "pulling image \{debug_quote(image)} with \{profile.as_str()} timed out after \{timeout_ms}ms",
      )
  }
  match outcome {
    Err(error) =>
      Err(
        "could not pull image \{debug_quote(image)} with \{profile.as_str()}: \{error}",
      )
    Ok(output) =>
      if output.exit_code == 0 {
        Ok(())
      } else {
        let stderr = output.stderr.trim().to_owned()
        let detail = if stderr.length() > 0 {
          tail(stderr, 500)
        } else {
          tail(output.stdout.trim().to_owned(), 500)
        }
        Err(
          "could not pull image \{debug_quote(image)} with \{profile.as_str()} (exit status: \{output.exit_code}): \{detail}",
        )
      }
  }
}
