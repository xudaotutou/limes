"""Launcher contract cases: runtime-agnostic local launcher, K8s launcher, fake runtimes."""

from __future__ import annotations

import json
import re

try:
    import fcntl
except ImportError:  # the Unix-only cases are skipped on other platforms
    fcntl = None
import os
import signal
import time

from harness_lib import (
    FAKE_BIN,
    FAKE_PROVIDER_KEY,
    FIXED_TS,
    TOKEN,
    case,
    compact_json,
    console_env,
    k8s_env,
    launch_record,
    local_env,
    pod_name_for,
    standard_meta,
    token_env,
)
from cases_read import _spawn_sleep, _wait_jsonl_rows


def _capture(ctx):
    return ctx.capture_runtime()


def _local_calls(capture, runtime="podman"):
    return capture.get("local", {}).get(runtime, [])


def _runs(capture, runtime="podman"):
    return [call for call in _local_calls(capture, runtime) if call["args"] and call["args"][0] == "run"]


# The console mints a fresh 32-byte MCP capability token for every launch, so an argv
# recorded verbatim would make a golden diverge from itself on the very next run. The
# token's presence is the launcher evidence; its value is not, so mask it in the fake
# runtime's log before the transcript reads it. The replacement is what a harness-wide
# normalization of `LIMES_MCP_SESSION_TOKEN=<hex>` produces.
MCP_SESSION_TOKEN_RE = re.compile(r"(LIMES_MCP_SESSION_TOKEN=)[0-9a-f]{64}")


def _mask_mcp_session_token(ctx, runtime="podman"):
    log = ctx.path(f".fake-runtime/{runtime}.log")
    try:
        text = log.read_text(encoding="utf-8")
    except FileNotFoundError:
        return
    masked = MCP_SESSION_TOKEN_RE.sub(r"\1<TOKEN>", text)
    if masked != text:
        log.write_text(masked, encoding="utf-8")


def _rm_calls(capture, runtime="podman"):
    return [call for call in _local_calls(capture, runtime) if call["args"] and call["args"][0] == "rm"]


def _arg_value(args, flag):
    try:
        return args[args.index(flag) + 1]
    except (ValueError, IndexError):
        return None


def _has(args, value):
    return value in args


def _subcommand(call):
    for arg in call["args"]:
        if arg in ("create", "get", "delete"):
            return arg
    return ""


def _kubectl(capture):
    return capture.get("kubectl", [])


def _kubectl_of(capture, subcommand):
    return [call for call in _kubectl(capture) if _subcommand(call) == subcommand]


def _manifest(create_call):
    stdin = create_call.get("stdin")
    return stdin if isinstance(stdin, dict) else {}


def _container(manifest, name):
    for container in manifest.get("spec", {}).get("containers", []):
        if container.get("name") == name:
            return container
    return {}


def _env_entry(container, name):
    for entry in container.get("env", []):
        if entry.get("name") == name:
            return entry
    return None


def _env_value(container, name):
    entry = _env_entry(container, name)
    if entry is None:
        return None
    return entry.get("value")


def _volume(manifest, name):
    for volume in manifest.get("spec", {}).get("volumes", []):
        if volume.get("name") == name:
            return volume
    return {}


def _mount(container, name):
    for mount in container.get("volumeMounts", []):
        if mount.get("name") == name:
            return mount
    return {}


def _key_never_on_argv_or_env(capture, runtime="podman"):
    for call in _local_calls(capture, runtime):
        if any(FAKE_PROVIDER_KEY in arg for arg in call["args"]):
            return False
        if call["key_in_env"] and runtime == "podman":
            # The gateway legitimately inherits the key in its environment; the
            # key value itself must never appear in argv.  The agent key check
            # is asserted separately below.
            continue
    return True


def _no_key_in_kubectl(capture):
    for call in _kubectl(capture):
        if call["key_in_env"]:
            return False
        if any(FAKE_PROVIDER_KEY in arg for arg in call["args"]):
            return False
        stdin = call.get("stdin")
        if isinstance(stdin, str) and FAKE_PROVIDER_KEY in stdin:
            return False
        if isinstance(stdin, dict) and FAKE_PROVIDER_KEY in json.dumps(stdin):
            return False
    return True


# --- read-only deployment -----------------------------------------------------------------

@case(
    "readonly_501",
    "launcher",
    "LIMES_LAUNCHER=none answers 501 to create and delete and executes nothing",
    env=console_env(
        LIMES_CONSOLE_TOKEN=TOKEN,
        LIMES_LAUNCHER="none",
        LIMES_LAUNCHER_CMD=f"{FAKE_BIN}/podman",
        LIMES_LAUNCHER_IMAGE="limes:test",
    ),
)
def readonly_501(ctx):
    ctx.write_key()
    ctx.write_session("cli-session")
    ctx.ensure_fake()
    ctx.observe("fake_runtime_installed", ctx.path(".fake-runtime/bin/podman").exists())
    ctx.post_json(
        "create read-only",
        "/api/sessions",
        {"task": "tidy the build"},
        token=TOKEN,
        expect_status=501,
        expect_error_contains=["does not start sessions", "LIMES_LAUNCHER=none"],
    )
    ctx.post_json(
        "create read-only invalid body",
        "/api/sessions",
        "not JSON",
        token=TOKEN,
        expect_status=501,
    )
    ctx.post_json(
        "create read-only blank task",
        "/api/sessions",
        {"task": "   "},
        token=TOKEN,
        expect_status=501,
    )
    ctx.delete(
        "delete read-only unknown",
        "/api/sessions/whatever",
        token=TOKEN,
        expect_status=501,
        expect_error_contains=["does not start sessions", "LIMES_LAUNCHER=none"],
    )
    ctx.delete("delete read-only existing", "/api/sessions/cli-session", token=TOKEN, expect_status=501)
    ctx.delete("delete read-only traversal", "/api/sessions/..%2fetc", token=TOKEN, expect_status=501)
    capture = _capture(ctx)
    ctx.check(lambda: _local_calls(capture) == [], "read-only deployment must run no runtime")
    ctx.check(lambda: ctx.read("launches.jsonl") is None, "read-only deployment writes no launch record")
    ctx.check(lambda: ctx.read("console-audit.jsonl") is None, "read-only deployment writes no audit")
    ctx.check(lambda: ctx.read("sessions/cli-session/meta.json") is not None, "fixture intact")


# --- local launcher: create ---------------------------------------------------------------

@case(
    "local_create",
    "launcher",
    "local create runs agent then gateway with the provider key isolated, creates the audit ledger dir, and records the launch",
    env=local_env(
        runtime="podman",
        LIMES_LAUNCHER_API_BASE="http://operator:s3cret@magpie.limes.svc.cluster.local:8080/v1",
        LIMES_LAUNCHER_API_STYLE="anthropic",
    ),
)
def local_create(ctx):
    ctx.write_key()
    ctx.fake.set_running(True)
    response = ctx.post_json(
        "create local session",
        "/api/sessions",
        {"task": "tidy the build", "session": "local-alpha", "model": "test-model"},
        token=TOKEN,
        expect_status=201,
        expect_json={
            "session": "local-alpha",
            "backend": "local",
            "containers": ["limes-local-alpha", "limes-local-alpha-gateway"],
        },
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after create")
    runs = _runs(capture)
    ctx.check(lambda: len(runs) == 2, f"one agent and one gateway run: {len(runs)}")
    if len(runs) < 2:
        return
    agent, gateway = runs[0], runs[1]
    ctx.check(lambda: _arg_value(agent["args"], "--name") == "limes-local-alpha", "agent container name")
    ctx.check(lambda: _arg_value(gateway["args"], "--name") == "limes-local-alpha-gateway", "gateway container name")
    ctx.check(lambda: not agent["key_in_env"], "agent runtime must not inherit the provider key")
    ctx.check(lambda: gateway["key_in_env"], "gateway runtime inherits the provider key")
    ctx.check(lambda: _key_never_on_argv_or_env(capture), "provider key never appears in argv")
    ctx.check(lambda: _has(agent["args"], "LIMES_HOME=/state"), "agent LIMES_HOME")
    ctx.check(lambda: _has(agent["args"], "LIMES_WORKDIR=/work"), "agent LIMES_WORKDIR")
    ctx.check(lambda: _has(agent["args"], "LIMES_EPHEMERAL=1"), "agent ephemeral workspace")
    ctx.check(lambda: _has(agent["args"], "LIMES_HUMAN_DIR=/human"), "agent human dir")
    ctx.check(lambda: _has(agent["args"], "LIMES_MODEL=test-model"), "requested model reaches the agent")
    ctx.check(lambda: _has(agent["args"], "LIMES_API_BASE=http://127.0.0.1:18990/v1"), "agent talks to loopback gateway")
    ctx.check(lambda: _has(agent["args"], "LIMES_LLM_PROXY=1"), "agent proxy switch")
    ctx.check(lambda: not any(arg.startswith("LIMES_API_STYLE") for arg in agent["args"]), "agent has no wire style")
    ctx.check(lambda: not any("magpie" in arg for arg in agent["args"]), "agent never sees the upstream")
    ctx.check(
        lambda: agent["args"][-4:] == ["run", "--session", "local-alpha", "tidy the build"],
        f"agent command tail: {agent['args'][-4:]}",
    )
    ctx.check(lambda: _has(gateway["args"], "--network=container:limes-local-alpha"), "gateway shares agent netns")
    ctx.check(lambda: _has(gateway["args"], "LIMES_GATEWAY_LISTEN=127.0.0.1:18990"), "gateway listener")
    ctx.check(
        lambda: _has(gateway["args"], "LIMES_API_BASE=http://operator:s3cret@magpie.limes.svc.cluster.local:8080/v1"),
        "gateway gets configured upstream",
    )
    ctx.check(lambda: _has(gateway["args"], "LIMES_API_STYLE=anthropic"), "gateway gets wire style")
    ctx.check(lambda: _has(gateway["args"], "LIMES_LEDGER_OWNER=operator"), "gateway gets ledger owner")
    ctx.check(lambda: not any("LIMES_LEDGER_OWNER" in arg for arg in agent["args"]), "agent gets no ledger owner")
    key_index = gateway["args"].index("LIMES_API_KEY") if "LIMES_API_KEY" in gateway["args"] else -1
    ctx.check(lambda: key_index > 0 and gateway["args"][key_index - 1] == "-e", "key inherited by name via -e")
    ctx.check(lambda: FAKE_PROVIDER_KEY not in json.dumps(capture), "provider key value never in argv/log")

    ctx.check(lambda: ctx.path("sessions/local-alpha").is_dir(), "session dir created")
    ctx.check(lambda: ctx.path("workspaces/local-alpha").is_dir(), "workspace dir created")
    ctx.check(lambda: ctx.path("ephemeral/local-alpha").is_dir(), "ephemeral dir created")
    ctx.check(lambda: ctx.path("human/local-alpha").is_dir(), "human dir created")
    ctx.check(lambda: ctx.read("sessions/local-alpha/owner") == "operator\n", "owner file written")
    ctx.check(lambda: ctx.read("sessions/local-alpha/meta.json") is None, "launcher does not invent meta.json")

    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 1, "one launch record")
    row = rows[0] if rows else {}
    ctx.check(lambda: row.get("session") == "local-alpha", "record session")
    ctx.check(lambda: row.get("backend") == "local", "record backend")
    ctx.check(lambda: row.get("task") == "tidy the build", "record task")
    ctx.check(lambda: row.get("containers") == ["limes-local-alpha", "limes-local-alpha-gateway"], "record containers")
    ctx.check(lambda: row.get("owner") == "operator", "record owner")
    ctx.check(lambda: row.get("ts", 0) > 0, "record timestamp")
    ctx.check(
        lambda: row.get("model_endpoint") == {
            "api_base": "http://magpie.limes.svc.cluster.local:8080/v1",
            "api_style": "anthropic",
        },
        f"record endpoint redacts userinfo: {row.get('model_endpoint')}",
    )
    ctx.check(lambda: "s3cret" not in json.dumps(row), "record never carries the URL credential")
    ctx.check(lambda: "human_claim" not in row and "stopped_at" not in row, "local launch has no k8s fields")

    ctx.get(
        "list after create",
        "/api/sessions",
        token=TOKEN,
        expect_status=200,
        expect_json=[
            {
                "session": "local-alpha",
                "status": "launching",
                "turns": 0,
                "cost_usd": 0.0,
                "task": "tidy the build",
                "owner": "operator",
            }
        ],
    )
    detail = ctx.get("detail launch-only local", "/api/sessions/local-alpha", token=TOKEN, expect_status=200)
    body = detail.json_or({})
    ctx.check(lambda: body.get("status") == "launching", "launch-only local status is launching while running")
    ctx.check(lambda: body.get("backend") == "local", "detail backend local")
    ctx.check(lambda: body.get("owner") == "operator", "detail owner")
    ctx.check(lambda: body.get("task") == "tidy the build", "detail task from record")
    ctx.check(lambda: body.get("turns") == 0 and body.get("cost_usd") == 0.0, "launch-only counters are zero")
    ctx.check(
        lambda: body.get("model_endpoint") == {
            "api_base": "http://magpie.limes.svc.cluster.local:8080/v1",
            "api_style": "anthropic",
        },
        f"detail endpoint redacted: {body.get('model_endpoint')}",
    )
    ctx.check(
        lambda: body.get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": True},
        f"launch-only capabilities: {body.get('capabilities')}",
    )
    ctx.check(lambda: "diagnostics" not in body, "no diagnostics while the container is running")
    ctx.check(lambda: body.get("running") is False, "no host lock means not running")
    ctx.get("events launch-only local", "/api/sessions/local-alpha/events", token=TOKEN, expect_status=200, expect_json=[])

    ctx.post_json(
        "message to launched local",
        "/api/sessions/local-alpha/messages",
        {"text": "hello local"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True},
    )
    ctx.check(lambda: ctx.read("human/local-alpha/inbox.jsonl") == "hello local\n", "local human channel inbox")
    ctx.check(lambda: ctx.read("sessions/local-alpha/human/inbox.jsonl") is None, "no inbox in session dir")
    ctx.post_json(
        "soft stop local launch without host.pid",
        "/api/sessions/local-alpha/stop",
        "{}",
        token=TOKEN,
        expect_status=409,
        expect_error_contains=["no running host", "host.pid"],
    )
    audit_rows = _wait_jsonl_rows(ctx, "console-audit.jsonl")
    ctx.check(
        lambda: [(r.get("action"), r.get("user"), r.get("session"), r.get("ok")) for r in audit_rows]
        == [("launch", "operator", "local-alpha", True), ("message", "operator", "local-alpha", True), ("stop", "operator", "local-alpha", False)],
        f"local audit rows: {audit_rows}",
    )
    ctx.check(lambda: not ctx.path("sessions/local-alpha/stop").exists(), "no stop file")


@case(
    "local_create_docker",
    "launcher",
    "the local launcher is runtime-agnostic: a fake docker command is driven the same way and mounts the audit ledger",
    env=local_env(runtime="docker"),
)
def local_create_docker(ctx):
    ctx.write_key()
    ctx.fake.set_running(True)
    ctx.post_json(
        "create with docker runtime",
        "/api/sessions",
        {"task": "docker task", "session": "local-docker"},
        token=TOKEN,
        expect_status=201,
        expect_json={
            "session": "local-docker",
            "backend": "local",
            "containers": ["limes-local-docker", "limes-local-docker-gateway"],
        },
    )
    capture = _capture(ctx)
    ctx.observe_runtime("docker runtime after create")
    runs = _runs(capture, "docker")
    ctx.check(lambda: len(runs) == 2, f"docker runtime ran agent and gateway: {len(runs)}")
    if len(runs) < 2:
        return
    ctx.check(lambda: not runs[0]["key_in_env"] and runs[1]["key_in_env"], "key isolation under docker")
    ctx.check(lambda: FAKE_PROVIDER_KEY not in json.dumps(capture), "key never in argv under docker")
    ctx.check(lambda: _arg_value(runs[0]["args"], "--name") == "limes-local-docker", "docker agent name")
    detail = ctx.get("detail docker session", "/api/sessions/local-docker", token=TOKEN, expect_status=200)
    ctx.check(lambda: detail.json_or({}).get("backend") == "local", "backend stays local regardless of runtime")
    ctx.check(lambda: ctx.read("sessions/local-docker/owner") == "operator\n", "owner file")


@case(
    "local_create_generated_id",
    "launcher",
    "omitting session generates a valid id; the launch and audit dir are recorded and readable",
    env=local_env(runtime="podman"),
)
def local_create_generated_id(ctx):
    ctx.write_key()
    ctx.fake.set_running(True)
    response = ctx.post_json(
        "create generated id",
        "/api/sessions",
        {"task": "generated id task"},
        token=TOKEN,
        expect_status=201,
    )
    body = response.json_or({})
    sid = body.get("session") if isinstance(body, dict) else None
    shape = {
        "present": isinstance(sid, str),
        "dash_parts": isinstance(sid, str) and len(sid.split("-")) == 2,
        "suffix_hex6": isinstance(sid, str) and len(sid.split("-")[-1]) == 6 and all(c in "0123456789abcdef" for c in sid.split("-")[-1]),
        "charset": isinstance(sid, str) and all(c.islower() or c.isdigit() or c == "-" for c in sid),
        "matches_pattern": isinstance(sid, str) and bool(__import__("re").fullmatch(r"\d{10,11}-[0-9a-f]{6}", sid)),
    }
    ctx.observe("generated_id_shape", shape)
    ctx.check(lambda: all(shape.values()), f"generated id shape: {sid!r}")
    if not isinstance(sid, str):
        return
    ctx.check(lambda: body.get("backend") == "local", "generated handle backend")
    ctx.check(
        lambda: body.get("containers") == [f"limes-{sid}", f"limes-{sid}-gateway"],
        f"containers derive from the generated id: {body.get('containers')}",
    )
    ctx.get("list generated", "/api/sessions", token=TOKEN, expect_status=200)
    detail = ctx.get("detail generated", f"/api/sessions/{sid}", token=TOKEN, expect_status=200)
    ctx.check(lambda: detail.json_or({}).get("backend") == "local", "generated detail backend")
    ctx.check(lambda: detail.json_or({}).get("status") == "launching", "generated detail status")
    ctx.get("events generated", f"/api/sessions/{sid}/events", token=TOKEN, expect_status=200, expect_json=[])
    ctx.post_json("message generated", f"/api/sessions/{sid}/messages", {"text": "hello generated"}, token=TOKEN, expect_status=200)
    ctx.check(lambda: ctx.read(f"human/{sid}/inbox.jsonl") == "hello generated\n", "generated inbox")
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 1 and rows[0].get("session") == sid, "generated id recorded")
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after generated create")
    runs = _runs(capture)
    ctx.check(lambda: len(runs) == 2, "generated start ran agent then gateway")
    ctx.check(lambda: _arg_value(runs[0]["args"], "--name") == f"limes-{sid}", "generated agent name")
    ctx.check(lambda: _arg_value(runs[1]["args"], "--name") == f"limes-{sid}-gateway", "generated gateway name")


@case(
    "local_create_validation",
    "launcher",
    "create validates task, session id and model before running anything",
    env=local_env(runtime="podman"),
)
def local_create_validation(ctx):
    ctx.write_key()
    ctx.fake.set_running(True)
    invalid = [
        ("not json", "not JSON", 400, ["body must be a JSON object"]),
        ("array body", "[]", 400, ["body must be a JSON object"]),
        ("missing task", "{}", 400, ["task"]),
        ("empty task", '{"task":""}', 400, ["task must not be empty"]),
        ("blank task", '{"task":"   "}', 400, ["task must not be empty"]),
        ("task too long", json.dumps({"task": "a" * 65537}), 413, ["at most 65536 bytes"]),
        ("session traversal", '{"task":"x","session":"../escape"}', 400, ["is invalid", "path separator"]),
        ("session slash", '{"task":"x","session":"a/b"}', 400, ["is invalid"]),
        ("session backslash", '{"task":"x","session":"a\\\\b"}', 400, ["is invalid"]),
        ("session dot", '{"task":"x","session":".hidden"}', 400, ["start with a dot"]),
        ("session dotdot", '{"task":"x","session":".."}', 400, [".."]),
        ("session too long", json.dumps({"task": "x", "session": "s" * 129}), 400, ["at most 128 bytes"]),
        ("model blank", '{"task":"x","model":""}', 400, ["model must not be blank"]),
        ("model too long", json.dumps({"task": "x", "model": "m" * 513}), 400, ["at most 512 bytes"]),
        ("model control", '{"task":"x","model":"bad\\nmodel"}', 400, ["control characters"]),
        ("task wrong type", '{"task":123}', 400, ["body must be a JSON object"]),
        ("session wrong type", '{"task":"x","session":123}', 400, ["body must be a JSON object"]),
    ]
    for label, body, expected_status, needles in invalid:
        ctx.post_json(
            f"invalid create {label}",
            "/api/sessions",
            body,
            token=TOKEN,
            expect_status=expected_status,
            expect_error_contains=needles,
        )
    capture = _capture(ctx)
    ctx.check(lambda: _runs(capture) == [], "no invalid create ran a container")
    ctx.check(lambda: ctx.read("launches.jsonl") is None, "no invalid create wrote a launch record")
    long_id = "s" * 128
    ctx.post_json(
        "valid 128-byte id",
        "/api/sessions",
        {"task": "long id task", "session": long_id},
        token=TOKEN,
        expect_status=201,
        expect_json={
            "session": long_id,
            "backend": "local",
            "containers": [f"limes-{long_id}", f"limes-{long_id}-gateway"],
        },
    )
    ctx.post_json(
        "valid with model and extra field",
        "/api/sessions",
        {"task": "tidy the build", "session": "valid-extra", "model": "test-model", "extra": True},
        token=TOKEN,
        expect_status=201,
        expect_json={
            "session": "valid-extra",
            "backend": "local",
            "containers": ["limes-valid-extra", "limes-valid-extra-gateway"],
        },
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after valid creates")
    runs = _runs(capture)
    ctx.check(lambda: len(runs) == 4, f"two valid starts, two runs each: {len(runs)}")
    ctx.check(lambda: _has(runs[2]["args"], "LIMES_MODEL=test-model"), "model reaches agent")
    ctx.check(lambda: ctx.read(f"sessions/{long_id}/owner") == "operator\n", "long id session created")


@case(
    "local_create_conflicts",
    "launcher",
    "an existing CLI, broken or another owner's session id is never adopted or reused",
    env=local_env(runtime="podman"),
)
def local_create_conflicts(ctx):
    ctx.write_key()
    ctx.fake.set_running(True)
    ctx.write_session("cli-id")
    ctx.write("sessions/broken/meta.json", "not json")
    ctx.write("sessions/owned-dir/owner", "bob\n")
    ctx.write("sessions/empty-dir/leftover.txt", "keep")
    for label, session_id, needles in [
        ("cli session", "cli-id", ["already exists", "never reused"]),
        ("broken meta", "broken", ["already exists", "never reused"]),
        ("owned by bob", "owned-dir", ["already belongs to", "bob", "never reused"]),
    ]:
        ctx.post_json(
            f"conflict {label}",
            "/api/sessions",
            {"task": "reuse", "session": session_id},
            token=TOKEN,
            expect_status=409,
            expect_error_contains=needles,
        )
    # A directory a failed launch left behind (no meta, no owner) is reusable.
    ctx.post_json(
        "reuse leftover directory",
        "/api/sessions",
        {"task": "retry", "session": "empty-dir"},
        token=TOKEN,
        expect_status=201,
    )
    ctx.check(lambda: ctx.read("sessions/empty-dir/leftover.txt") == "keep", "pre-existing file survives reuse")
    ctx.check(lambda: ctx.read("sessions/empty-dir/owner") == "operator\n", "owner written on reuse")
    ctx.post_json(
        "fresh session",
        "/api/sessions",
        {"task": "fresh", "session": "fresh-id"},
        token=TOKEN,
        expect_status=201,
    )
    ctx.post_json(
        "retry fresh id",
        "/api/sessions",
        {"task": "again", "session": "fresh-id"},
        token=TOKEN,
        expect_status=409,
        expect_error_contains=["already exists", "never reused"],
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after conflicts")
    ctx.check(lambda: len(_runs(capture)) == 4, "only the two accepted creates ran containers")
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: [r.get("session") for r in rows] == ["empty-dir", "fresh-id"], "only accepted creates recorded")


@case(
    "local_create_idempotent",
    "launcher",
    "a repeated create with the same request_id returns the original handle marked replayed and starts nothing",
    env=local_env(runtime="podman"),
    unix_only=True,
)
def local_create_idempotent(ctx):
    ctx.write_key()
    ctx.fake.set_running(True)
    body = {"task": "tidy the build", "session": "idem-alpha", "request_id": "req-1"}
    ctx.post_json(
        "create idempotent session",
        "/api/sessions",
        body,
        token=TOKEN,
        expect_status=201,
        expect_json={
            "session": "idem-alpha",
            "backend": "local",
            "containers": ["limes-idem-alpha", "limes-idem-alpha-gateway"],
        },
    )
    replay = ctx.post_json(
        "replay identical request",
        "/api/sessions",
        body,
        token=TOKEN,
        expect_status=201,
        expect_json={
            "session": "idem-alpha",
            "backend": "local",
            "containers": ["limes-idem-alpha", "limes-idem-alpha-gateway"],
            "replayed": True,
        },
    )
    ctx.check(lambda: replay.json_or({}).get("replayed") is True, "the repeat is marked replayed")
    # Deduplication must not bypass the existing-session rule: a new intent on the same
    # session id is a conflict, keyed or not.
    ctx.post_json(
        "different request id on the same session",
        "/api/sessions",
        {"task": "tidy the build", "session": "idem-alpha", "request_id": "req-2"},
        token=TOKEN,
        expect_status=409,
        expect_error_contains=["already exists", "never reused"],
    )
    # The key is opaque but bounded: blank, non-string and oversized are refusals.
    ctx.post_json(
        "blank request id",
        "/api/sessions",
        {"task": "tidy the build", "session": "idem-blank", "request_id": "   "},
        token=TOKEN,
        expect_status=400,
        expect_error_contains=["request_id must not be blank"],
    )
    ctx.post_json(
        "non-string request id",
        "/api/sessions",
        {"task": "tidy the build", "session": "idem-type", "request_id": 7},
        token=TOKEN,
        expect_status=400,
        expect_error_contains=["request_id: invalid type", "expected a string"],
    )
    ctx.post_json(
        "oversized request id",
        "/api/sessions",
        {"task": "tidy the build", "session": "idem-long", "request_id": "r" * 129},
        token=TOKEN,
        expect_status=400,
        expect_error_contains=["request_id must be at most 128 bytes"],
    )
    _mask_mcp_session_token(ctx)
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after create, replay and refusals")
    runs = _runs(capture)
    ctx.check(lambda: len(runs) == 2, f"one agent and one gateway run, replay starts nothing: {len(runs)}")
    if len(runs) < 2:
        return
    ctx.check(lambda: _arg_value(runs[0]["args"], "--name") == "limes-idem-alpha", "first run is the agent")
    ctx.check(lambda: _arg_value(runs[1]["args"], "--name") == "limes-idem-alpha-gateway", "second run is the gateway")
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 1, f"the replay writes no second launch record: {len(rows)}")
    row = rows[0] if rows else {}
    ctx.check(lambda: row.get("session") == "idem-alpha", "record session")
    ctx.check(lambda: row.get("backend") == "local", "record backend")
    ctx.check(lambda: row.get("task") == "tidy the build", "record task")
    ctx.check(lambda: row.get("request_id") == "req-1", f"record carries the request id: {row.get('request_id')}")
    ctx.check(
        lambda: all(not ctx.path(f"sessions/{name}").exists() for name in ("idem-blank", "idem-type", "idem-long")),
        "a refused request_id created no session directory",
    )


@case(
    "local_start_failures",
    "launcher",
    "missing/empty key and failing runtime runs return 500, clean up and write no launch record",
    env=local_env(runtime="podman"),
)
def local_start_failures(ctx):
    ctx.fake.set_running(True)
    # No provider key file at all: the gateway would have no key.
    ctx.post_json(
        "start without key file",
        "/api/sessions",
        {"task": "no key", "session": "no-key"},
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["provider key file", "LIMES_PROVIDER_KEY_FILE"],
    )
    ctx.check(lambda: _runs(_capture(ctx)) == [], "no runtime ran without a key")
    ctx.check(lambda: ctx.read("sessions/no-key/owner") == "operator\n", "owner written before key read")
    ctx.check(lambda: ctx.path("human/no-key").is_dir() and ctx.path("ephemeral/no-key").is_dir(), "launch dirs prepared before key read")
    ctx.write_key("")
    ctx.post_json(
        "start with empty key file",
        "/api/sessions",
        {"task": "empty key", "session": "empty-key"},
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["is empty", "LIMES_PROVIDER_KEY_FILE"],
    )
    ctx.check(lambda: _runs(_capture(ctx)) == [], "no runtime ran with an empty key")
    ctx.write_key()
    ctx.fake.set_flag("run-fails")
    ctx.post_json(
        "start where agent run fails",
        "/api/sessions",
        {"task": "agent fails", "session": "agent-fails"},
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["could not start the session", "could not start the agent container", "run-fails"],
    )
    capture = _capture(ctx)
    ctx.check(lambda: len(_runs(capture)) == 1, "agent failure ran only the agent")
    ctx.check(lambda: _rm_calls(capture) == [], "agent failure has nothing to clean up")
    ctx.fake.clear_flag("run-fails")
    ctx.fake.set_flag("gateway-fails")
    ctx.post_json(
        "start where gateway run fails",
        "/api/sessions",
        {"task": "gateway fails", "session": "gateway-fails"},
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["could not start the gateway container", "gateway-fails"],
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after gateway failure")
    runs = _runs(capture)
    rms = _rm_calls(capture)
    ctx.check(lambda: len(runs) == 3, f"one agent run before the failed gateway and ...: {len(runs)}")
    ctx.check(lambda: len(rms) == 1, f"one cleanup rm after gateway failure: {len(rms)}")
    ctx.check(
        lambda: rms[0]["args"] == ["rm", "-f", "limes-gateway-fails", "limes-gateway-fails-gateway"],
        f"cleanup removes both containers: {rms[0]['args']}",
    )
    ctx.fake.clear_flag("gateway-fails")
    ctx.post_json(
        "start succeeds after failures",
        "/api/sessions",
        {"task": "works now", "session": "ok-after"},
        token=TOKEN,
        expect_status=201,
    )
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: [r.get("session") for r in rows] == ["ok-after"], f"failed launches wrote no record: {rows}")
    ctx.check(lambda: ctx.path("sessions/gateway-fails").is_dir(), "failed launch dirs remain")


# --- local launcher: delete, status, capabilities -----------------------------------------

@case(
    "local_delete",
    "launcher",
    "DELETE removes exactly the containers the console started, records the stop, and refuses foreign sessions",
    env=local_env(runtime="kiri"),
    unix_only=True,
)
def local_delete(ctx):
    ctx.write_key()
    ctx.fake.set_running(True)
    ctx.write_session("by-hand")
    ctx.post_json(
        "create local-beta",
        "/api/sessions",
        {"task": "tidy the build", "session": "local-beta"},
        token=TOKEN,
        expect_status=201,
    )
    ctx.observe_runtime("runtime after create")

    # A held lock enables soft stop for a local launch, even before meta exists.
    ctx.write("sessions/local-beta/.lock", "")
    lock_file = open(ctx.path("sessions/local-beta/.lock"), "r+")
    fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
    try:
        locked = ctx.get("detail local locked", "/api/sessions/local-beta", token=TOKEN, expect_status=200)
        ctx.check(lambda: locked.json_or({}).get("running") is True, "launch-only local with held lock reports running")
        ctx.check(
            lambda: locked.json_or({}).get("capabilities")
            == {"send_message": True, "stop_command": True, "stop_session": True},
            f"locked local capabilities: {locked.json_or({}).get('capabilities')}",
        )
    finally:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
        lock_file.close()
    unlocked = ctx.get("detail local unlocked", "/api/sessions/local-beta", token=TOKEN, expect_status=200)
    ctx.check(lambda: unlocked.json_or({}).get("capabilities", {}).get("stop_command") is False, "released lock removes stop_command")
    ctx.check(lambda: unlocked.json_or({}).get("capabilities", {}).get("stop_session") is True, "stop_session stays true")

    ctx.post_json(
        "message local-beta",
        "/api/sessions/local-beta/messages",
        {"text": "local hello"},
        token=TOKEN,
        expect_status=200,
    )
    ctx.check(lambda: ctx.read("human/local-beta/inbox.jsonl") == "local hello\n", "local inbox")

    ctx.delete(
        "delete foreign session",
        "/api/sessions/by-hand",
        token=TOKEN,
        expect_status=409,
        expect_error_contains=["was not started by this console", "launches.jsonl"],
    )
    ctx.delete(
        "delete nonexistent",
        "/api/sessions/never-existed",
        token=TOKEN,
        expect_status=404,
        expect_error_contains='no session with id "never-existed"',
    )
    ctx.delete(
        "delete traversal id",
        "/api/sessions/..%2fetc",
        token=TOKEN,
        expect_status=400,
    )
    capture = _capture(ctx)
    ctx.check(lambda: _rm_calls(capture, "kiri") == [], "refused deletes ran no rm")

    ctx.delete(
        "delete local-beta",
        "/api/sessions/local-beta",
        token=TOKEN,
        expect_status=200,
        expect_json={
            "ok": True,
            "session": "local-beta",
            "backend": "local",
            "stopped": ["limes-local-beta", "limes-local-beta-gateway"],
        },
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after first delete")
    rms = _rm_calls(capture, "kiri")
    ctx.check(lambda: len(rms) == 1, f"one rm call: {len(rms)}")
    ctx.check(
        lambda: rms[0]["args"] == ["rm", "-f", "limes-local-beta", "limes-local-beta-gateway"],
        f"rm args: {rms[0]['args']}",
    )
    after = ctx.get("detail after first delete", "/api/sessions/local-beta", token=TOKEN, expect_status=200)
    ctx.check(lambda: after.json_or({}).get("status") == "stopped", "stop marker derives stopped")
    ctx.check(
        lambda: after.json_or({}).get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": False},
        "after delete capabilities",
    )
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 2, f"launch + stop marker: {len(rows)}")
    ctx.check(lambda: rows[0].get("stopped_at") is None and rows[1].get("stopped_at", 0) > 0, "stop marker is appended")
    ctx.check(lambda: rows[1].get("backend") == "local" and rows[1].get("session") == "local-beta", "stop marker keeps identity")

    # Deleting again is not an error: the containers are already gone.
    ctx.delete("delete local-beta again", "/api/sessions/local-beta", token=TOKEN, expect_status=200)
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 3, "a second delete appends another stop marker")

    # A failing runtime surfaces as 500 and leaves the session's launch record alone.
    ctx.fake.set_flag("rm-fails")
    ctx.post_json(
        "create local-gamma",
        "/api/sessions",
        {"task": "will fail to stop", "session": "local-gamma"},
        token=TOKEN,
        expect_status=201,
    )
    ctx.delete(
        "delete local-gamma when rm fails",
        "/api/sessions/local-gamma",
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["could not stop session", "rm-fails"],
    )
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: [r.get("session") for r in rows] == ["local-beta", "local-beta", "local-beta", "local-gamma"], "failed stop writes no stop marker")
    ctx.check(lambda: rows[-1].get("stopped_at") is None, "local-gamma record is not marked stopped")
    audit_rows = _wait_jsonl_rows(ctx, "console-audit.jsonl")
    ctx.check(
        lambda: [(r.get("action"), r.get("session"), r.get("ok")) for r in audit_rows]
        == [
            ("launch", "local-beta", True),
            ("message", "local-beta", True),
            ("stop", "local-beta", True),
            ("stop", "local-beta", True),
            ("launch", "local-gamma", True),
            ("stop", "local-gamma", False),
        ],
        f"local audit rows: {audit_rows}",
    )
    ctx.check(lambda: ctx.read("sessions/by-hand/transcript.json") is not None, "foreign fixture untouched")


@case(
    "local_status_view",
    "launcher",
    "local launch status maps runtime running/exited/unknown to launching/exited/failed/unknown with diagnostics",
    env=local_env(runtime="podman"),
)
def local_status_view(ctx):
    ctx.write_key()
    ctx.append_launch(launch_record("state-check", ts=300, task="state task", owner="operator"))
    ctx.append_launch(launch_record("stopped-check", ts=250, task="stopped task", owner="operator", stopped_at=290))
    # A runtime container exists for state-check and has exited 1; the stopped-check
    # container is gone (inspect says no such container).
    ctx.fake.create_container("limes-state-check", running=False, exit_code=1)
    rows = ctx.get(
        "list default exited-1",
        "/api/sessions",
        token=TOKEN,
        expect_status=200,
    ).json_or([])
    ctx.check(
        lambda: [(r.get("session"), r.get("status")) for r in rows]
        == [("state-check", "failed"), ("stopped-check", "stopped")],
        f"default statuses: {rows}",
    )
    detail = ctx.get("detail exited-1", "/api/sessions/state-check", token=TOKEN)
    body = detail.json_or({})
    ctx.check(lambda: body.get("status") == "failed", "exit code 1 maps to failed")
    ctx.check(lambda: body.get("diagnostics") == {"phase": None, "exit_code": 1, "containers": [], "events": []}, f"local diagnostics: {body.get('diagnostics')}")
    ctx.check(lambda: body.get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": True}, "exited capabilities")

    ctx.fake.set_running(True)
    rows = ctx.get("list running", "/api/sessions", token=TOKEN, expect_status=200).json_or([])
    ctx.check(lambda: [(r.get("session"), r.get("status")) for r in rows] == [("state-check", "launching"), ("stopped-check", "stopped")], f"running statuses: {rows}")
    detail = ctx.get("detail running", "/api/sessions/state-check", token=TOKEN)
    ctx.check(lambda: detail.json_or({}).get("status") == "launching", "running maps to launching")
    ctx.check(lambda: "diagnostics" not in detail.json_or({}), "running has no diagnostics")
    stopped = ctx.get("detail stopped while running", "/api/sessions/stopped-check", token=TOKEN)
    ctx.check(lambda: stopped.json_or({}).get("status") == "stopped", "stopped marker wins when no failure is reported")
    ctx.check(lambda: stopped.json_or({}).get("capabilities", {}).get("stop_session") is False, "stopped launch cannot be stopped again")

    ctx.fake.set_running(False)
    ctx.fake.set_exit_code(0)
    rows = ctx.get("list exited-0", "/api/sessions", token=TOKEN, expect_status=200).json_or([])
    ctx.check(lambda: [(r.get("session"), r.get("status")) for r in rows] == [("state-check", "exited"), ("stopped-check", "stopped")], f"exited-0 statuses: {rows}")
    detail = ctx.get("detail exited-0", "/api/sessions/state-check", token=TOKEN)
    ctx.check(lambda: detail.json_or({}).get("status") == "exited", "exit code 0 maps to exited")
    ctx.check(lambda: "diagnostics" not in detail.json_or({}), "clean exit has no diagnostics")

    ctx.fake.set_inspect_fails(True)
    rows = ctx.get("list inspect fails", "/api/sessions", token=TOKEN, expect_status=200).json_or([])
    ctx.check(lambda: [(r.get("session"), r.get("status")) for r in rows] == [("state-check", "unknown"), ("stopped-check", "stopped")], f"inspect-fails statuses: {rows}")
    detail = ctx.get("detail inspect fails", "/api/sessions/state-check", token=TOKEN)
    ctx.check(lambda: detail.json_or({}).get("status") == "unknown", "unanswerable runtime maps to unknown")
    ctx.check(lambda: "diagnostics" not in detail.json_or({}), "unknown runtime yields no diagnostics")
    ctx.fake.set_inspect_fails(False)

    # A meta-backed local launch still reports launcher diagnostics and the held-lock state.
    ctx.append_launch(launch_record("local-meta", ts=280, task="meta task", owner="operator"))
    ctx.write_session("local-meta", meta=standard_meta("local-meta", task="meta task", status="running", started="epoch:200"))
    ctx.fake.create_container("limes-local-meta", running=False, exit_code=7)
    detail = ctx.get("detail meta exited-7", "/api/sessions/local-meta", token=TOKEN)
    body = detail.json_or({})
    ctx.check(lambda: body.get("status") == "stopped", "stale running meta derives stopped")
    ctx.check(lambda: body.get("diagnostics") == {"phase": None, "exit_code": 7, "containers": [], "events": []}, f"meta launch diagnostics: {body.get('diagnostics')}")
    ctx.check(lambda: body.get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": True}, "meta launch capabilities")
    ctx.fake.set_running(True)
    detail = ctx.get("detail meta while running", "/api/sessions/local-meta", token=TOKEN)
    ctx.check(lambda: "diagnostics" not in detail.json_or({}), "running runtime yields no diagnostics")
    rows = ctx.get("list final mixed", "/api/sessions", token=TOKEN, expect_status=200).json_or([])
    ctx.check(
        lambda: [(r.get("session"), r.get("status")) for r in rows]
        == [("state-check", "launching"), ("stopped-check", "stopped"), ("local-meta", "stopped")],
        f"mixed list order/status: {rows}",
    )
    ctx.check(lambda: {r.get("session"): r.get("owner") for r in rows} == {"state-check": "operator", "stopped-check": "operator", "local-meta": "operator"}, "owners")


# --- Kubernetes launcher ------------------------------------------------------------------

@case(
    "k8s_create_and_manage",
    "k8s",
    "K8s create sends one Pod manifest with the key only in the gateway; human claim messages, stop and delete",
    env=k8s_env(
        human_pvc="claim-a",
        LIMES_LAUNCHER_API_BASE="http://magpie.limes.svc.cluster.local:8080/v1",
        LIMES_LAUNCHER_API_STYLE="auto",
    ),
    unix_only=True,
)
def k8s_create_and_manage(ctx):
    ctx.write_key()
    response = ctx.post_json(
        "create k8s session",
        "/api/sessions",
        {"task": "talk to me", "session": "pod-1", "model": "test-model"},
        token=TOKEN,
        expect_status=201,
        expect_json={"session": "pod-1", "backend": "k8s", "containers": ["limes-pod-1"]},
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after k8s create")
    creates = _kubectl_of(capture, "create")
    ctx.check(lambda: len(creates) == 1, f"one kubectl create: {len(creates)}")
    if not creates:
        return
    create = creates[0]
    ctx.check(lambda: create["args"] == ["--namespace", "limes", "create", "-f", "-"], f"create args: {create['args']}")
    ctx.check(lambda: not create["key_in_env"], "kubectl never inherits the provider key")
    manifest = _manifest(create)
    ctx.check(lambda: manifest.get("kind") == "Pod", "manifest is a Pod")
    ctx.check(lambda: manifest.get("metadata", {}).get("name") == "limes-pod-1", "pod name")
    ctx.check(
        lambda: manifest.get("metadata", {}).get("labels")
        == {"app.kubernetes.io/name": "limes", "limes/session": "pod-1", "limes/managed-by": "console"},
        f"pod labels: {manifest.get('metadata', {}).get('labels')}",
    )
    containers = manifest.get("spec", {}).get("containers", [])
    ctx.check(lambda: [c.get("name") for c in containers] == ["agent", "gateway"], "containers are agent then gateway")
    agent = _container(manifest, "agent")
    gateway = _container(manifest, "gateway")
    ctx.check(lambda: _env_entry(agent, "LIMES_API_KEY") is None, "agent env has no provider key")
    ctx.check(lambda: _env_value(gateway, "LIMES_API_KEY") == FAKE_PROVIDER_KEY, "gateway env carries the inlined key")
    ctx.check(lambda: _env_value(agent, "LIMES_API_BASE") == "http://127.0.0.1:18990/v1", "agent loopback base")
    ctx.check(lambda: _env_value(gateway, "LIMES_API_BASE") == "http://magpie.limes.svc.cluster.local:8080/v1", "gateway upstream")
    ctx.check(lambda: _env_value(gateway, "LIMES_API_STYLE") == "auto", "gateway style")
    ctx.check(lambda: _env_value(gateway, "LIMES_LEDGER_OWNER") == "operator", "gateway ledger owner")
    ctx.check(lambda: _env_entry(agent, "LIMES_LEDGER_OWNER") is None, "agent has no ledger owner")
    ctx.check(lambda: _env_value(agent, "LIMES_MODEL") == "test-model", "agent model")
    ctx.check(lambda: agent.get("command", [])[-4:] == ["run", "--session", "pod-1", "talk to me"], f"agent command: {agent.get('command')}")
    human_volume = _volume(manifest, "human")
    ctx.check(lambda: human_volume.get("persistentVolumeClaim", {}).get("claimName") == "claim-a", f"human volume claim: {human_volume}")
    human_mount = _mount(agent, "human")
    ctx.check(lambda: human_mount.get("mountPath") == "/human" and human_mount.get("readOnly") is True and human_mount.get("subPath") == "pod-1", f"human mount: {human_mount}")
    ctx.check(lambda: _mount(gateway, "human") == {}, "gateway has no human mount")
    ctx.check(lambda: not any(FAKE_PROVIDER_KEY in arg for arg in create["args"]), "key never on kubectl argv")

    ctx.check(lambda: ctx.path("human/pod-1").is_dir(), "human subPath dir created before create")
    ctx.check(lambda: not ctx.path("sessions/pod-1").exists(), "k8s launch creates no local session dir")
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 1, "one launch record")
    record = rows[0] if rows else {}
    ctx.check(lambda: record.get("session") == "pod-1" and record.get("backend") == "k8s", "record identity")
    ctx.check(lambda: record.get("owner") == "operator", "record owner")
    ctx.check(lambda: record.get("human_claim") == "claim-a", "record human claim")
    ctx.check(lambda: record.get("containers") == ["limes-pod-1"], "record pod")
    ctx.check(
        lambda: record.get("model_endpoint") == {"api_base": "http://magpie.limes.svc.cluster.local:8080/v1", "api_style": "auto"},
        f"record endpoint: {record.get('model_endpoint')}",
    )
    ctx.check(lambda: FAKE_PROVIDER_KEY not in json.dumps(record), "launch record holds no key")

    ctx.get(
        "list k8s launch-only",
        "/api/sessions",
        token=TOKEN,
        expect_status=200,
        expect_json=[
            {
                "session": "pod-1",
                "status": "unknown",
                "turns": 0,
                "cost_usd": 0.0,
                "task": "talk to me",
                "owner": "operator",
            }
        ],
    )
    detail = ctx.get("detail k8s launch-only", "/api/sessions/pod-1", token=TOKEN, expect_status=200)
    body = detail.json_or({})
    ctx.check(lambda: body.get("status") == "unknown", "no Pod answer maps to unknown")
    ctx.check(lambda: body.get("backend") == "k8s", "detail backend")
    ctx.check(lambda: body.get("owner") == "operator", "detail owner")
    ctx.check(
        lambda: body.get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": True},
        f"k8s matching-claim capabilities: {body.get('capabilities')}",
    )
    ctx.check(
        lambda: body.get("model_endpoint") == {"api_base": "http://magpie.limes.svc.cluster.local:8080/v1", "api_style": "auto"},
        "detail endpoint",
    )
    ctx.check(lambda: "diagnostics" not in body, "missing Pod means no diagnostics")
    ctx.check(lambda: body.get("started", "").startswith("epoch:"), "launch-only started from ts")
    ctx.get("events k8s launch-only", "/api/sessions/pod-1/events", token=TOKEN, expect_status=200, expect_json=[])

    ctx.post_json(
        "message k8s shared claim",
        "/api/sessions/pod-1/messages",
        {"text": "hello Pod"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True},
    )
    ctx.check(lambda: ctx.read("human/pod-1/inbox.jsonl") == "hello Pod\n", "message reaches shared human subPath")
    ctx.check(lambda: not ctx.path("sessions/pod-1/human/inbox.jsonl").exists(), "no fallback into the session dir")
    ctx.post_json(
        "soft stop k8s refused",
        "/api/sessions/pod-1/stop",
        "{}",
        token=TOKEN,
        expect_status=501,
        expect_error_contains=["Kubernetes", "DELETE"],
    )

    # A held local lock must never enable soft stop for a Pod.
    ctx.write("sessions/pod-1/.lock", "")
    lock_file = open(ctx.path("sessions/pod-1/.lock"), "r+")
    fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
    try:
        locked = ctx.get("detail k8s locked", "/api/sessions/pod-1", token=TOKEN, expect_status=200)
        ctx.check(lambda: locked.json_or({}).get("running") is True, "local lock visible")
        ctx.check(
            lambda: locked.json_or({}).get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": True},
            "k8s soft stop is never a capability",
        )
    finally:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
        lock_file.close()
    ctx.remove("sessions/pod-1")

    # DELETE proves the Pod is ours via labels, then deletes it.
    ctx.fake.write_managed_pod("pod-1", phase="Running")
    ctx.delete(
        "delete k8s session",
        "/api/sessions/pod-1",
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True, "session": "pod-1", "backend": "k8s", "stopped": ["limes-pod-1"]},
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after k8s delete")
    deletes = _kubectl_of(capture, "delete")
    ctx.check(lambda: len(deletes) == 1, f"one kubectl delete: {len(deletes)}")
    if deletes:
        ctx.check(lambda: deletes[0]["args"] == ["--namespace", "limes", "delete", "pod", "limes-pod-1", "--grace-period=5"], f"delete args: {deletes[0]['args']}")
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 2 and rows[1].get("stopped_at", 0) > 0, "stop marker appended")
    ctx.fake.clear_pod()
    after = ctx.get("detail after k8s delete", "/api/sessions/pod-1", token=TOKEN, expect_status=200)
    body = after.json_or({})
    ctx.check(lambda: body.get("status") == "stopped", "stopped after delete")
    ctx.check(lambda: body.get("capabilities") == {"send_message": False, "stop_command": False, "stop_session": False}, f"stopped k8s capabilities: {body.get('capabilities')}")
    ctx.post_json(
        "message stopped k8s session",
        "/api/sessions/pod-1/messages",
        {"text": "after stop"},
        token=TOKEN,
        expect_status=409,
        expect_error_contains="stopped",
    )
    ctx.check(lambda: ctx.read("human/pod-1/inbox.jsonl") == "hello Pod\n", "no message written after stop")
    ctx.delete("delete k8s session again", "/api/sessions/pod-1", token=TOKEN, expect_status=200)
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: len(rows) == 3, "second delete appends a stop marker")
    audit_rows = _wait_jsonl_rows(ctx, "console-audit.jsonl")
    ctx.check(
        lambda: [(r.get("action"), r.get("user"), r.get("session"), r.get("ok")) for r in audit_rows]
        == [
            ("launch", "operator", "pod-1", True),
            ("message", "operator", "pod-1", True),
            ("stop", "operator", "pod-1", True),
            ("stop", "operator", "pod-1", True),
        ],
        f"k8s audit rows: {audit_rows}",
    )


@case(
    "k8s_human_claim_rules",
    "k8s",
    "a Pod's human channel needs a launch claim matching the console's configured claim",
    env=k8s_env(human_pvc="claim-b"),
)
def k8s_human_claim_rules(ctx):
    ctx.append_launch(
        launch_record("pod-match", ts=100, backend="k8s", task="matching claim", owner="operator", human_claim="claim-b")
    )
    ctx.append_launch(
        launch_record("pod-mismatch", ts=101, backend="k8s", task="mismatched claim", owner="operator", human_claim="claim-a")
    )
    ctx.append_launch(
        launch_record("pod-legacy", ts=102, backend="k8s", task="legacy record", owner="operator")
    )
    ctx.append_launch(
        launch_record("pod-stopped", ts=103, backend="k8s", task="stopped pod", owner="operator", human_claim="claim-b", stopped_at=150)
    )
    rows = ctx.get(
        "list claim rules",
        "/api/sessions",
        token=TOKEN,
        expect_status=200,
        expect_json=[
            {"session": "pod-stopped", "status": "stopped", "turns": 0, "cost_usd": 0.0, "task": "stopped pod", "owner": "operator"},
            {"session": "pod-legacy", "status": "unknown", "turns": 0, "cost_usd": 0.0, "task": "legacy record", "owner": "operator"},
            {"session": "pod-mismatch", "status": "unknown", "turns": 0, "cost_usd": 0.0, "task": "mismatched claim", "owner": "operator"},
            {"session": "pod-match", "status": "unknown", "turns": 0, "cost_usd": 0.0, "task": "matching claim", "owner": "operator"},
        ],
    )
    match = ctx.get("detail matching claim", "/api/sessions/pod-match", token=TOKEN, expect_status=200)
    ctx.check(
        lambda: match.json_or({}).get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": True},
        f"matching claim capabilities: {match.json_or({}).get('capabilities')}",
    )
    mismatch = ctx.get("detail mismatched claim", "/api/sessions/pod-mismatch", token=TOKEN, expect_status=200)
    ctx.check(
        lambda: mismatch.json_or({}).get("capabilities") == {"send_message": False, "stop_command": False, "stop_session": True},
        f"mismatched claim capabilities: {mismatch.json_or({}).get('capabilities')}",
    )
    ctx.post_json(
        "message mismatched claim",
        "/api/sessions/pod-mismatch/messages",
        {"text": "wrong claim"},
        token=TOKEN,
        expect_status=501,
        expect_error_contains=["Kubernetes", "LIMES_LAUNCHER_HUMAN_PVC", "claim-a", "claim-b"],
    )
    ctx.post_json(
        "message legacy record",
        "/api/sessions/pod-legacy/messages",
        {"text": "old pod"},
        token=TOKEN,
        expect_status=501,
        expect_error_contains=["Kubernetes", "human_claim", "LIMES_LAUNCHER_HUMAN_PVC"],
    )
    ctx.post_json(
        "message stopped pod",
        "/api/sessions/pod-stopped/messages",
        {"text": "after stop"},
        token=TOKEN,
        expect_status=409,
        expect_error_contains="stopped",
    )
    stopped = ctx.get("detail stopped pod", "/api/sessions/pod-stopped", token=TOKEN, expect_status=200)
    ctx.check(
        lambda: stopped.json_or({}).get("capabilities") == {"send_message": False, "stop_command": False, "stop_session": False},
        f"stopped pod capabilities: {stopped.json_or({}).get('capabilities')}",
    )
    ctx.post_json(
        "message matching claim prepares shared dir",
        "/api/sessions/pod-match/messages",
        {"text": "seeded hello"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True},
    )
    ctx.check(lambda: ctx.read("human/pod-match/inbox.jsonl") == "seeded hello\n", "shared inbox prepared and written")
    ctx.check(lambda: not ctx.path("sessions/pod-match/human/inbox.jsonl").exists(), "no fallback inbox")
    ctx.check(lambda: not ctx.path("human/pod-mismatch").exists(), "mismatched message created no human dir")
    ctx.check(lambda: not ctx.path("human/pod-legacy").exists(), "legacy message created no human dir")
    ctx.check(lambda: not ctx.path("human/pod-stopped").exists(), "stopped message created no human dir")
    ctx.post_json("soft stop launch-only pod", "/api/sessions/pod-match/stop", "{}", token=TOKEN, expect_status=501, expect_error_contains=["Kubernetes", "DELETE"])
    ctx.get("events launch-only pod", "/api/sessions/pod-match/events", token=TOKEN, expect_status=200, expect_json=[])


@case(
    "k8s_no_human_inline",
    "k8s",
    "without a human claim, messaging is refused; the key file is inlined into the gateway env only",
    env=k8s_env(inline_key=True),
)
def k8s_no_human_inline(ctx):
    ctx.write_key()
    ctx.post_json(
        "create k8s inline key",
        "/api/sessions",
        {"task": "no human", "session": "pod-inline"},
        token=TOKEN,
        expect_status=201,
        expect_json={"session": "pod-inline", "backend": "k8s", "containers": ["limes-pod-inline"]},
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after inline create")
    creates = _kubectl_of(capture, "create")
    ctx.check(lambda: len(creates) == 1, "one create")
    if not creates:
        return
    manifest = _manifest(creates[0])
    gateway = _container(manifest, "gateway")
    agent = _container(manifest, "agent")
    ctx.check(lambda: _env_value(gateway, "LIMES_API_KEY") == FAKE_PROVIDER_KEY, "inline key in gateway env")
    ctx.check(lambda: _env_entry(agent, "LIMES_API_KEY") is None, "agent has no key")
    ctx.check(lambda: _volume(manifest, "human") == {"name": "human", "emptyDir": {}}, f"human volume is emptyDir: {_volume(manifest, 'human')}")
    ctx.check(lambda: "subPath" not in _mount(agent, "human"), "no shared claim subPath")
    ctx.check(lambda: not creates[0]["key_in_env"], "kubectl env has no key")
    ctx.check(lambda: not any(FAKE_PROVIDER_KEY in arg for arg in creates[0]["args"]), "key not on argv")
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: "human_claim" not in rows[0], "no human_claim recorded")
    detail = ctx.get("detail no human claim", "/api/sessions/pod-inline", token=TOKEN, expect_status=200)
    ctx.check(
        lambda: detail.json_or({}).get("capabilities") == {"send_message": False, "stop_command": False, "stop_session": True},
        f"no-claim capabilities: {detail.json_or({}).get('capabilities')}",
    )
    ctx.post_json(
        "message without human claim",
        "/api/sessions/pod-inline/messages",
        {"text": "hello?"},
        token=TOKEN,
        expect_status=501,
        expect_error_contains=["Kubernetes", "no human_claim", "LIMES_LAUNCHER_HUMAN_PVC"],
    )
    ctx.post_json("stop k8s", "/api/sessions/pod-inline/stop", "{}", token=TOKEN, expect_status=501, expect_error_contains=["Kubernetes", "DELETE"])
    ctx.check(lambda: not ctx.path("human/pod-inline").exists(), "refused message created no human dir")
    ctx.fake.write_managed_pod("pod-inline", phase="Running")
    ctx.delete("delete inline pod", "/api/sessions/pod-inline", token=TOKEN, expect_status=200)


@case(
    "k8s_key_secret",
    "k8s",
    "an existing Secret reference wins over the key file; the key is never read or inlined",
    env=k8s_env(key_secret="limes-credentials", inline_key=True),
)
def k8s_key_secret(ctx):
    ctx.write_key()
    ctx.post_json(
        "create k8s secret session",
        "/api/sessions",
        {"task": "secret ref", "session": "pod-secret"},
        token=TOKEN,
        expect_status=201,
        expect_json={"session": "pod-secret", "backend": "k8s", "containers": ["limes-pod-secret"]},
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after secret create")
    creates = _kubectl_of(capture, "create")
    ctx.check(lambda: len(creates) == 1, "one create")
    if not creates:
        return
    manifest = _manifest(creates[0])
    gateway = _container(manifest, "gateway")
    agent = _container(manifest, "agent")
    entry = _env_entry(gateway, "LIMES_API_KEY")
    ctx.check(lambda: entry is not None, "gateway names the key")
    ctx.check(
        lambda: entry.get("valueFrom", {}).get("secretKeyRef") == {"name": "limes-credentials", "key": "provider-key"},
        f"secret ref: {entry}",
    )
    ctx.check(lambda: "value" not in entry, "no inline value when a Secret is used")
    ctx.check(lambda: _env_entry(agent, "LIMES_API_KEY") is None, "agent has no key entry")
    ctx.check(lambda: _no_key_in_kubectl(capture), "key value never read into the manifest, argv or env")
    ctx.check(lambda: not any(FAKE_PROVIDER_KEY in json.dumps(manifest) for _ in [0]), "key file value is not in the manifest")


@case(
    "k8s_human_subpath_failure",
    "k8s",
    "a human claim whose subPath cannot be created fails before kubectl runs and records nothing",
    env=k8s_env(human_pvc="claim-a", key_secret="limes-credentials"),
)
def k8s_human_subpath_failure(ctx):
    ctx.write("human", "not a directory")
    ctx.post_json(
        "create with blocked human root",
        "/api/sessions",
        {"task": "cannot mount", "session": "pod-human-fail"},
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["human channel directory", "LIMES_LAUNCHER_HUMAN_PVC"],
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after subpath failure")
    ctx.check(lambda: _kubectl(capture) == [], "no kubectl call when the human subPath cannot be created")
    ctx.check(lambda: ctx.read("launches.jsonl") is None, "no launch record written")


@case(
    "k8s_create_failure",
    "k8s",
    "kubectl create failure is a 500 naming the Pod and writes no launch record",
    env=k8s_env(human_pvc="claim-a", key_secret="limes-credentials"),
)
def k8s_create_failure(ctx):
    ctx.fake.set_flag("create-fails")
    ctx.post_json(
        "create with failing kubectl",
        "/api/sessions",
        {"task": "cannot create", "session": "pod-create-fail"},
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["could not create Pod", "Pod is invalid"],
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after create failure")
    creates = _kubectl_of(capture, "create")
    ctx.check(lambda: len(creates) == 1, "kubectl create was attempted once")
    ctx.check(lambda: _kubectl_of(capture, "delete") == [], "a failed create has nothing to delete")
    ctx.check(lambda: ctx.read("launches.jsonl") is None, "no launch record on failed create")
    ctx.check(lambda: ctx.path("human/pod-create-fail").is_dir(), "human subPath is prepared before create")
    ctx.fake.clear_flag("create-fails")
    ctx.post_json(
        "create succeeds after failure",
        "/api/sessions",
        {"task": "works", "session": "pod-ok"},
        token=TOKEN,
        expect_status=201,
    )
    rows = _wait_jsonl_rows(ctx, "launches.jsonl")
    ctx.check(lambda: [r.get("session") for r in rows] == ["pod-ok"], "only the successful create recorded")


@case(
    "k8s_key_file_missing",
    "k8s",
    "an inline-key k8s launch fails clearly when the key file is missing",
    env=k8s_env(human_pvc="claim-a"),
)
def k8s_key_file_missing(ctx):
    ctx.post_json(
        "create with missing key file",
        "/api/sessions",
        {"task": "no key", "session": "pod-key-fail"},
        token=TOKEN,
        expect_status=500,
        expect_error_contains=["provider key file", "LIMES_PROVIDER_KEY_FILE"],
    )
    capture = _capture(ctx)
    ctx.observe_runtime("runtime after missing key")
    ctx.check(lambda: _kubectl(capture) == [], "no kubectl call without a key")
    ctx.check(lambda: ctx.read("launches.jsonl") is None, "no launch record without a key")
    ctx.check(lambda: ctx.path("human/pod-key-fail").is_dir(), "human subPath prepared before the key is read")


@case(
    "k8s_diagnostics",
    "k8s",
    "Pod phase/container states and bounded recent events become diagnostics; foreign or missing Pods are not trusted",
    env=k8s_env(key_secret="limes-credentials"),
)
def k8s_diagnostics(ctx):
    ctx.append_launch(launch_record("pod-fail", ts=200, backend="k8s", task="failing pod", owner="operator"))
    ctx.append_launch(launch_record("pod-foreign", ts=201, backend="k8s", task="foreign pod", owner="operator"))
    events = [
        {
            "type": "Warning",
            "reason": "BackOff",
            "message": f"event-{index:02d}",
            "lastTimestamp": f"2026-01-01T00:00:{index:02d}Z",
            "involvedObject": {"kind": "Pod", "name": "limes-pod-fail"},
        }
        for index in range(1, 13)
    ]
    events.append(
        {
            "type": "Warning",
            "reason": "OtherPod",
            "message": "other-pod-event",
            "lastTimestamp": "2026-01-01T00:00:59Z",
            "involvedObject": {"kind": "Pod", "name": "some-other-pod"},
        }
    )
    events.append(
        {
            "type": "Normal",
            "reason": "NodeEvent",
            "message": "node-event",
            "lastTimestamp": "2026-01-01T00:00:58Z",
            "involvedObject": {"kind": "Node", "name": "node-1"},
        }
    )
    ctx.fake.write_events(events)
    ctx.fake.write_pod_json(
        ctx.fake.managed_pod(
            "pod-fail",
            status={
                "phase": "Failed",
                "containerStatuses": [
                    {
                        "name": "agent",
                        "state": {
                            "terminated": {
                                "exitCode": 2,
                                "reason": "Error",
                                "message": "agent crashed\nsecond line",
                            }
                        },
                    },
                    {
                        "name": "gateway",
                        "state": {
                            "waiting": {
                                "reason": "CrashLoopBackOff",
                                "message": "back-off restarting failed container",
                            }
                        },
                    },
                ],
            },
        )
    )
    detail = ctx.get("detail failing pod", "/api/sessions/pod-fail", token=TOKEN, expect_status=200)
    body = detail.json_or({})
    diagnostics = body.get("diagnostics")
    ctx.check(lambda: body.get("status") == "failed", "failed Pod maps to failed")
    ctx.check(lambda: isinstance(diagnostics, dict), f"diagnostics present: {diagnostics}")
    ctx.check(lambda: diagnostics.get("phase") == "Failed", "phase copied")
    ctx.check(lambda: diagnostics.get("exit_code") is None, "k8s diagnostics has no top-level exit_code")
    containers = diagnostics.get("containers", [])
    ctx.check(lambda: [c.get("name") for c in containers] == ["agent", "gateway"], "container diagnostics order")
    ctx.check(
        lambda: containers[0] == {"name": "agent", "state": "terminated", "reason": "Error", "exit_code": 2, "message": "agent crashed\nsecond line"},
        f"agent diagnostic: {containers[0] if containers else None}",
    )
    ctx.check(
        lambda: containers[1] == {"name": "gateway", "state": "waiting", "reason": "CrashLoopBackOff", "exit_code": None, "message": "back-off restarting failed container"},
        f"gateway diagnostic: {containers[1] if len(containers) > 1 else None}",
    )
    diag_events = diagnostics.get("events", [])
    ctx.check(lambda: len(diag_events) == 10, f"events capped at 10: {len(diag_events)}")
    ctx.check(lambda: [e.get("message") for e in diag_events] == [f"event-{i:02d}" for i in range(3, 13)], "newest ten matching Pod events, oldest first")
    ctx.check(lambda: all(e.get("type") == "Warning" and e.get("reason") == "BackOff" for e in diag_events), "event fields copied")
    ctx.check(lambda: "some-other-pod" not in json.dumps(diagnostics) and "node-event" not in json.dumps(diagnostics), "foreign events excluded")
    rows = ctx.get("list failing pod", "/api/sessions", token=TOKEN, expect_status=200).json_or([])
    ctx.check(
        lambda: [(r.get("session"), r.get("status")) for r in rows] == [("pod-foreign", "unknown"), ("pod-fail", "failed")],
        f"list statuses: {rows}",
    )

    # A Pod without the console's labels is foreign: no diagnostics, no 500, status unknown.
    ctx.fake.write_pod_json(ctx.fake.managed_pod("pod-fail", managed=False))
    foreign = ctx.get("detail foreign pod", "/api/sessions/pod-fail", token=TOKEN, expect_status=200)
    ctx.check(lambda: foreign.json_or({}).get("status") == "unknown", "foreign Pod is not trusted")
    ctx.check(lambda: "diagnostics" not in foreign.json_or({}), "foreign Pod yields no diagnostics")
    rows = ctx.get("list foreign pod", "/api/sessions", token=TOKEN, expect_status=200).json_or([])
    ctx.check(lambda: [r.get("status") for r in rows] == ["unknown", "unknown"], f"foreign list statuses: {rows}")

    ctx.fake.set_flag("get-fails")
    failing = ctx.get("detail kubectl forbidden", "/api/sessions/pod-fail", token=TOKEN, expect_status=200)
    ctx.check(lambda: failing.json_or({}).get("status") == "unknown", "a failing kubectl is unknown, not 500")
    ctx.check(lambda: "diagnostics" not in failing.json_or({}), "failing kubectl yields no diagnostics")
    ctx.fake.clear_flag("get-fails")

    ctx.fake.clear_pod()
    missing = ctx.get("detail missing pod", "/api/sessions/pod-fail", token=TOKEN, expect_status=200)
    ctx.check(lambda: missing.json_or({}).get("status") == "unknown", "missing Pod is unknown")
    ctx.check(lambda: "diagnostics" not in missing.json_or({}), "missing Pod yields no diagnostics")

    # A Pending Pod with ordinary startup waits is not a failure: it is still launching.
    ctx.fake.write_pod_json(
        ctx.fake.managed_pod(
            "pod-fail",
            status={
                "phase": "Pending",
                "containerStatuses": [
                    {"name": "agent", "state": {"waiting": {"reason": "ContainerCreating"}}},
                    {"name": "gateway", "state": {"waiting": {"reason": "PodInitializing"}}},
                ],
            },
        )
    )
    pending = ctx.get("detail pending pod", "/api/sessions/pod-fail", token=TOKEN, expect_status=200)
    ctx.check(lambda: pending.json_or({}).get("status") == "launching", "pending Pod maps to launching")
    ctx.check(lambda: "diagnostics" not in pending.json_or({}), "ordinary startup wait is not a failure")
    rows = ctx.get("list pending pod", "/api/sessions", token=TOKEN, expect_status=200).json_or([])
    ctx.check(
        lambda: [(r.get("session"), r.get("status")) for r in rows] == [("pod-foreign", "unknown"), ("pod-fail", "launching")],
        f"pending list statuses: {rows}",
    )
