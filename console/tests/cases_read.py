"""Read-only, auth, static, write and retention contract cases (token mode)."""

from __future__ import annotations

import json

try:
    import fcntl
except ImportError:  # the Unix-only cases are skipped on other platforms
    fcntl = None
import os
import shutil
import signal
import subprocess
import time

from harness_lib import (
    Case,
    FIXED_TS,
    LEDGER,
    OLD_MTIME,
    RICH_AGENT_EXEC,
    RICH_EXEC,
    RICH_LEDGER,
    RICH_LEGACY_TRANSCRIPT,
    RICH_TRANSCRIPT,
    TOKEN,
    TRANSCRIPT,
    UI_APP_JS,
    UI_INDEX,
    case,
    compact_json,
    launch_record,
    local_env,
    pod_name_for,
    standard_meta,
    token_env,
)


# --- auth ---------------------------------------------------------------------------------

@case("health_public", "read", "health is public, constant JSON; wrong methods are 405 with Allow", env=token_env())
def health_public(ctx):
    ctx.write_session("demo")
    ctx.get(
        "health without token",
        "/api/health",
        expect_status=200,
        expect_json={"ok": True},
        expect_headers={"content-type": "application/json"},
    )
    ctx.get("health with wrong token", "/api/health", token="not-the-token", expect_status=200, expect_json={"ok": True})
    ctx.get("health with real token", "/api/health", token=TOKEN, expect_status=200, expect_json={"ok": True})
    ctx.get("health with query", "/api/health?probe=1", expect_status=200, expect_json={"ok": True})
    ctx.request("HEAD health", "HEAD", "/api/health", expect_status=200, expect_headers={"content-type": "application/json"})
    ctx.post(
        "POST health without token",
        "/api/health",
        expect_status=405,
        expect_headers={"allow": "GET,HEAD"},
    )
    ctx.post("POST health with token", "/api/health", token=TOKEN, expect_status=405)
    ctx.get(
        "health trailing slash is unknown API",
        "/api/health/",
        token=TOKEN,
        expect_status=404,
        expect_json={"error": "no such endpoint"},
    )


@case("auth_token_required", "read", "every API route but health requires the bearer token; 401 shape", env=token_env())
def auth_token_required(ctx):
    ctx.write_session("demo", meta=standard_meta("demo", status="done"))
    expected_error = {"error": "missing or invalid bearer token"}
    routes = [
        "/api/sessions",
        "/api/sessions/demo",
        "/api/sessions/demo/events",
        "/api/sessions/demo/events?since=0",
        "/api/sessions/demo/events?since=later",
        "/api/sessions/demo/messages",
        "/api/sessions/demo/stop",
        "/api/retention",
        "/api/retention/prune",
        "/api/unknown",
        "/api/unknown/deeper/path",
        "/api/health/",
    ]
    for index, path in enumerate(routes):
        ctx.get(
            f"no token GET {path}",
            path,
            expect_status=401,
            expect_json=expected_error,
            expect_headers={"content-type": "application/json", "www-authenticate": "Bearer"},
        )
    # Auth runs before body parsing and before route lookup.
    ctx.post_json(
        "no token POST messages invalid body",
        "/api/sessions/demo/messages",
        "this is not JSON",
        expect_status=401,
        expect_json=expected_error,
    )
    ctx.post_json(
        "no token POST messages valid body",
        "/api/sessions/demo/messages",
        {"text": "hello"},
        expect_status=401,
    )
    ctx.post_json(
        "no token POST stop",
        "/api/sessions/demo/stop",
        "{}",
        expect_status=401,
    )
    ctx.post_json(
        "no token POST create",
        "/api/sessions",
        {"task": "tidy the build"},
        expect_status=401,
    )
    ctx.post(
        "no token POST unknown",
        "/api/nope",
        expect_status=401,
        expect_json=expected_error,
    )
    ctx.delete("no token DELETE session", "/api/sessions/demo", expect_status=401)

    # Wrong tokens: wrong value, longer, one byte short, and an empty bearer value.
    for label, token in [
        ("wrong", "wrong"),
        ("longer", TOKEN + "-but-longer"),
        ("short", TOKEN[:-1]),
        ("empty", ""),
    ]:
        ctx.get(
            f"wrong token {label}",
            "/api/sessions",
            token=token,
            expect_status=401,
            expect_json=expected_error,
            expect_headers={"www-authenticate": "Bearer"},
        )
    # Malformed Authorization headers: no scheme, wrong scheme, two tokens.
    for label, header in [
        ("bare token", TOKEN),
        ("basic scheme", "Basic dXNlcjpwYXNz"),
        ("scheme only", "Bearer"),
        ("two parts", f"Bearer {TOKEN} extra"),
    ]:
        ctx.get(
            f"malformed Authorization {label}",
            "/api/sessions",
            headers={"Authorization": header},
            expect_status=401,
            expect_json=expected_error,
        )
    # The scheme is case-insensitive and extra whitespace is tolerated.
    ctx.get("lowercase bearer", "/api/sessions", headers={"Authorization": f"bearer {TOKEN}"}, expect_status=200)
    ctx.get("extra spacing", "/api/sessions", headers={"Authorization": f"BEARER   {TOKEN}"}, expect_status=200)

    # The real token opens the API and shows the documented row.
    ctx.get(
        "real token session list",
        "/api/sessions",
        token=TOKEN,
        expect_status=200,
        expect_json=[
            {
                "session": "demo",
                "status": "done",
                "turns": 3,
                "cost_usd": 0.25,
                "task": "tidy the build",
                "owner": None,
            }
        ],
    )


@case("unknown_api_404", "read", "unknown API paths are JSON 404 after auth; auth-before-404", env=token_env())
def unknown_api_404(ctx):
    ctx.write_session("demo")
    for path in ["/api/nope", "/api/nope/", "/api/sessions/unknown/unknown", "/api/retention/prune/extra"]:
        ctx.get(
            f"no token GET {path}",
            path,
            expect_status=401,
            expect_json={"error": "missing or invalid bearer token"},
        )
        ctx.get(
            f"token GET {path}",
            path,
            token=TOKEN,
            expect_status=404,
            expect_json={"error": "no such endpoint"},
            expect_headers={"content-type": "application/json"},
        )
    ctx.post(
        "no token POST /api/nope",
        "/api/nope",
        expect_status=401,
        expect_json={"error": "missing or invalid bearer token"},
        expect_headers={"www-authenticate": "Bearer"},
    )
    ctx.post(
        "token POST /api/nope",
        "/api/nope",
        token=TOKEN,
        expect_status=405,
        expect_headers={"allow": "GET,HEAD"},
    )


@case("api_methods_and_edges", "read", "405 Allow headers, HEAD, slash and query edges, /api shell boundary", env=token_env())
def api_methods_and_edges(ctx):
    ctx.write_session("demo", meta=standard_meta("demo", status="done"))
    ctx.request("HEAD sessions token", "HEAD", "/api/sessions", token=TOKEN, expect_status=200)
    ctx.request(
        "HEAD sessions no token",
        "HEAD",
        "/api/sessions",
        expect_status=401,
        expect_headers={"www-authenticate": "Bearer"},
    )
    ctx.request("PUT shell path", "PUT", "/app.js", expect_status=405)
    ctx.request("OPTIONS shell path", "OPTIONS", "/app.js", expect_status=405)
    ctx.delete("DELETE /api/sessions", "/api/sessions", token=TOKEN, expect_status=405)
    ctx.post("POST events", "/api/sessions/demo/events", token=TOKEN, expect_status=405)
    ctx.get("GET messages", "/api/sessions/demo/messages", token=TOKEN, expect_status=405)
    ctx.post("POST retention report", "/api/retention", token=TOKEN, expect_status=405)
    ctx.get("GET retention prune", "/api/retention/prune", token=TOKEN, expect_status=405)
    ctx.post("POST /api/nope token", "/api/nope", token=TOKEN, expect_status=405)

    # /api without the slash is outside the API prefix and goes to the shell route.
    ctx.get(
        "GET /api no token",
        "/api",
        expect_status=404,
        expect_json={"error": "no such endpoint"},
        expect_headers={"content-type": "application/json"},
    )
    ctx.get("GET /api/ no token", "/api/", expect_status=401)
    ctx.get("GET /api/ token", "/api/", token=TOKEN, expect_status=404, expect_json={"error": "no such endpoint"})
    ctx.get("GET sessions/ no token", "/api/sessions/", expect_status=401)
    ctx.get(
        "GET sessions/ token",
        "/api/sessions/",
        token=TOKEN,
        expect_status=404,
        expect_json={"error": "no such endpoint"},
    )
    # Uppercase /API is not under /api, so it is the public shell route (no auth).
    ctx.get(
        "GET uppercase API is shell",
        "/API/sessions",
        expect_status=404,
        expect_headers={"content-type": "text/plain; charset=utf-8"},
        expect_body_contains="no UI build",
    )
    # Query strings do not disturb exact route matching.
    ctx.get("GET sessions with query", "/api/sessions?x=1", token=TOKEN, expect_status=200)
    ctx.get("GET detail with query", "/api/sessions/demo?x=1", token=TOKEN, expect_status=200)


# --- reads --------------------------------------------------------------------------------

@case("sessions_list", "read", "the session list: fields, ordering, and non-session directories", env=token_env())
def sessions_list(ctx):
    ctx.write_session("probe")
    ctx.write(
        "sessions/bench/meta.json",
        compact_json(
            {
                "session": "bench",
                "task": "benchmark it",
                "turns": 7,
                "cost_usd": 0.5,
                "status": "done",
                "started": "epoch:100",
            }
        ),
    )
    ctx.mkdir("sessions/not-yet")
    ctx.write("sessions/nameless/meta.json", compact_json({"turns": 3}))
    ctx.write("sessions/bad-json/meta.json", "this is not json")
    ctx.write("sessions/partial/meta.json", compact_json({"session": "partial"}))
    ctx.write(
        "sessions/weird/meta.json",
        compact_json(
            {
                "session": "weird",
                "task": 42,
                "turns": "three",
                "cost_usd": "free",
                "status": 7,
                "started": False,
            }
        ),
    )
    ctx.get(
        "session list",
        "/api/sessions",
        token=TOKEN,
        expect_status=200,
        expect_headers={"content-type": "application/json"},
        expect_json=[
            {
                "session": "probe",
                "status": "stopped",
                "turns": 3,
                "cost_usd": 0.25,
                "task": "tidy the build",
                "owner": None,
            },
            {"session": "bench", "status": "done", "turns": 7, "cost_usd": 0.5, "task": "benchmark it", "owner": None},
            {"session": "partial", "status": "unknown", "turns": 0, "cost_usd": 0.0, "task": "", "owner": None},
            {"session": "weird", "status": "unknown", "turns": 0, "cost_usd": 0.0, "task": "", "owner": None},
        ],
    )
    response = ctx.get("session list repeat", "/api/sessions", token=TOKEN, expect_status=200)
    ctx.check(lambda: isinstance(response.json_or(None), list) and len(response.json()) == 4, "list must be an array of 4 rows")
    ctx.check(
        lambda: sorted(response.json()[0].keys()) == ["cost_usd", "owner", "session", "status", "task", "turns"],
        "row field set must be closed",
    )


@case("session_detail", "read", "detail equals meta plus summary, defaults, 404 and stale-running derivation", env=token_env())
def session_detail(ctx):
    ctx.write_session(
        "demo",
        meta={
            "session": "demo",
            "task": "tidy the build",
            "turns": 5,
            "in_tokens": 100,
            "out_tokens": 20,
            "cached_tokens": 7,
            "cost_usd": 0.125,
            "status": "done",
            "started": "epoch:200",
            "finished": "epoch:300",
            "summary": "all clean",
            "harness": "minimal",
            "component_sha256": "abc123",
        },
    )
    ctx.write(
        "sessions/stale/meta.json",
        compact_json(
            {
                "session": "stale",
                "task": "was running",
                "turns": 1,
                "cost_usd": 0.0,
                "status": "running",
                "started": "epoch:300",
            }
        ),
    )
    ctx.write(
        "sessions/done/meta.json",
        compact_json(
            {
                "session": "done",
                "task": "finished it",
                "turns": 2,
                "cost_usd": 0.0,
                "status": "done",
                "started": "epoch:200",
            }
        ),
    )
    ctx.write("sessions/stale/transcript.json", TRANSCRIPT)
    stale_before = ctx.read("sessions/stale/meta.json")
    ctx.mkdir("sessions/bare")
    ctx.write("sessions/bare/transcript.json", TRANSCRIPT)

    ctx.get(
        "detail demo",
        "/api/sessions/demo",
        token=TOKEN,
        expect_status=200,
        expect_json={
            "session": "demo",
            "task": "tidy the build",
            "status": "done",
            "turns": 5,
            "in_tokens": 100,
            "out_tokens": 20,
            "cached_tokens": 7,
            "cost_usd": 0.125,
            "started": "epoch:200",
            "finished": "epoch:300",
            "summary": "all clean",
            "running": False,
            "owner": None,
            "backend": None,
            "capabilities": {"send_message": True, "stop_command": False, "stop_session": False},
            "harness": "minimal",
            "component_sha256": "abc123",
            "subtasks": [
                {
                    "id": 1,
                    "kind": "shell",
                    "harness": None,
                    "at": "log/tasks/1.log",
                    "state": "done",
                    "output": "",
                },
                {
                    "id": 2,
                    "kind": "agent",
                    "harness": None,
                    "at": "agents/agent-2",
                    "state": "cancelled",
                    "output": None,
                },
            ],
        },
    )
    ctx.get(
        "detail missing",
        "/api/sessions/nope",
        token=TOKEN,
        expect_status=404,
        expect_error_contains='no session with id "nope"',
    )
    stale = ctx.get(
        "detail stale running",
        "/api/sessions/stale",
        token=TOKEN,
        expect_status=200,
    )
    ctx.check(lambda: stale.json_or({}).get("status") == "stopped", "stale running meta must derive stopped")
    ctx.check(lambda: stale.json_or({}).get("running") is False, "stale running meta must report running false")
    ctx.check(lambda: stale.json_or({}).get("backend") is None, "CLI session backend is null")
    ctx.check(lambda: ctx.read("sessions/stale/meta.json") == stale_before, "deriving stopped must not rewrite meta.json")
    ctx.get(
        "detail done",
        "/api/sessions/done",
        token=TOKEN,
        expect_status=200,
    )
    ctx.check(lambda: ctx.read("sessions/done/meta.json") is not None, "meta stays")
    bare = ctx.get("detail bare directory", "/api/sessions/bare", token=TOKEN, expect_status=200)
    ctx.check(lambda: bare.json_or({}).get("session") == "bare", "a directory with no meta answers with its directory id")
    ctx.check(lambda: bare.json_or({}).get("status") == "unknown", "default meta status is unknown")
    ctx.check(lambda: bare.json_or({}).get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": False}, "bare capabilities")


@case("session_detail_live_lock", "read", "a held session lock reports running and enables soft stop", env=token_env(), unix_only=True)
def session_detail_live_lock(ctx):
    ctx.write_session("live")
    lock_path = ctx.path("sessions/live/.lock")
    ctx.write("sessions/live/.lock", "")
    lock_file = open(lock_path, "r+")
    fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
    try:
        detail = ctx.get("detail with held lock", "/api/sessions/live", token=TOKEN, expect_status=200)
        ctx.check(lambda: detail.json_or({}).get("status") == "running", "held lock must report running")
        ctx.check(lambda: detail.json_or({}).get("running") is True, "held lock must report running true")
        ctx.check(
            lambda: detail.json_or({}).get("capabilities")
            == {"send_message": True, "stop_command": True, "stop_session": False},
            "held lock capabilities",
        )
        listing = ctx.get("list with held lock", "/api/sessions", token=TOKEN, expect_status=200)
        ctx.check(lambda: listing.json_or([{}])[0].get("status") == "running", "list sees the lock")
    finally:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
        lock_file.close()
    detail = ctx.get("detail after lock released", "/api/sessions/live", token=TOKEN, expect_status=200)
    ctx.check(lambda: detail.json_or({}).get("status") == "stopped", "released lock derives stopped")
    ctx.check(lambda: detail.json_or({}).get("capabilities", {}).get("stop_command") is False, "no lock, no soft stop")


@case("session_detail_harness_subtasks", "read", "detail names the harness, component digest and delegated subtasks", env=token_env())
def session_detail_harness_subtasks(ctx):
    ctx.write(
        "sessions/loops/meta.json",
        compact_json(
            {
                "session": "loops",
                "task": "split the work",
                "turns": 4,
                "cost_usd": 0.002,
                "status": "done",
                "started": "epoch:400",
                "harness": "minimal",
                "component_sha256": "abc123",
            }
        ),
    )
    ctx.write("sessions/loops/log/tasks/index.jsonl", RICH_LEDGER)
    response = ctx.get("detail loops", "/api/sessions/loops", token=TOKEN, expect_status=200)
    body = response.json_or({})
    ctx.check(lambda: body.get("harness") == "minimal", "harness recorded")
    ctx.check(lambda: body.get("component_sha256") == "abc123", "component digest recorded")
    subtasks = body.get("subtasks") if isinstance(body, dict) else None
    ctx.check(lambda: isinstance(subtasks, list) and len(subtasks) == 4, f"four subtasks expected, got {subtasks!r}")
    ctx.check(lambda: subtasks[0].get("kind") == "agent" and subtasks[0].get("harness") == "plan", "agent subtask harness")
    ctx.check(lambda: subtasks[0].get("state") == "done", "agent subtask merged start+end")
    ctx.check(lambda: subtasks[1].get("kind") == "shell" and subtasks[1].get("harness") is None, "shell subtask has no harness")
    ctx.check(lambda: subtasks[2].get("state") == "failed", "end-only subtask takes its terminal state")
    ctx.check(lambda: subtasks[3].get("state") == "running", "start-only subtask is still running")


@case("sessions_events", "read", "events merge transcript then ledger, page by absolute seq, 400 bad cursor", env=token_env())
def sessions_events(ctx):
    ctx.write_session("demo")
    ctx.mkdir("sessions/bare")
    response = ctx.get("events full", "/api/sessions/demo/events", token=TOKEN, expect_status=200)
    events = response.json_or(None)
    kinds = ["system", "tool", "model", "tool", "human", "status", "task", "done", "task", "done"]
    ctx.check(lambda: isinstance(events, list) and len(events) == 10, "ten merged events")
    ctx.check(lambda: [event.get("kind") for event in events] == kinds, "event kind order")
    ctx.check(lambda: [event.get("seq") for event in events] == list(range(10)), "absolute zero-based seq")
    ctx.check(lambda: events[4].get("detail") == "use make -j4", "human prefix is stripped")
    ctx.check(lambda: all("at" not in event for event in events), "no recorded timestamp means no at field")
    ctx.check(lambda: events[2].get("detail") == '{"action":"exec","shell":"make"}', "assistant content is preserved")

    page = ctx.get("events since 4", "/api/sessions/demo/events?since=4", token=TOKEN, expect_status=200)
    ctx.check(lambda: [event.get("seq") for event in page.json_or([])] == [5, 6, 7, 8, 9], "since=4 page")
    empty = ctx.get("events since 9", "/api/sessions/demo/events?since=9", token=TOKEN, expect_status=200)
    ctx.check(lambda: empty.json_or(None) == [], "since=9 is empty")
    ctx.get(
        "events bad cursor",
        "/api/sessions/demo/events?since=later",
        token=TOKEN,
        expect_status=400,
        expect_error_contains="since",
    )
    ctx.get("events negative cursor", "/api/sessions/demo/events?since=-1", token=TOKEN, expect_status=400)
    ctx.get("events empty cursor", "/api/sessions/demo/events?since=", token=TOKEN, expect_status=400)
    ctx.get(
        "events unknown session",
        "/api/sessions/nope/events",
        token=TOKEN,
        expect_status=404,
        expect_error_contains='no session with id "nope"',
    )
    ctx.get(
        "events bare directory",
        "/api/sessions/bare/events",
        token=TOKEN,
        expect_status=200,
        expect_json=[],
    )


@case("events_rich_timeline", "read", "canonical transcript, exec records, agents, ledger and torn lines", env=token_env())
def events_rich_timeline(ctx):
    ctx.write("sessions/rich/meta.json", compact_json(standard_meta("rich", status="done")))
    ctx.write("sessions/rich/memory/transcript.json", RICH_TRANSCRIPT)
    ctx.write("sessions/rich/transcript.json", RICH_LEGACY_TRANSCRIPT)
    ctx.write("sessions/rich/exec.jsonl", RICH_EXEC)
    ctx.write("sessions/rich/agents/agent-1/exec.jsonl", RICH_AGENT_EXEC)
    ctx.write("sessions/rich/log/tasks/index.jsonl", RICH_LEDGER)
    response = ctx.get("events rich", "/api/sessions/rich/events", token=TOKEN, expect_status=200)
    events = response.json_or(None)
    ctx.check(lambda: isinstance(events, list), "rich timeline is a list")
    ctx.check(lambda: all("LEGACY-TRANSCRIPT-SHOULD-NOT-WIN" not in json.dumps(event) for event in events), "canonical memory/transcript wins")
    kinds = [event.get("kind") for event in events]
    ctx.check(lambda: kinds[:6] == ["system", "tool", "model", "tool", "human", "status"], f"transcript kinds: {kinds}")
    ctx.check(lambda: kinds[6] == "unknown", "unknown role is carried as unknown")
    ctx.check(lambda: kinds.count("task") >= 2 and kinds.count("done") >= 2, "ledger tasks and done events present")
    details = [event.get("detail", "") for event in events]
    ctx.check(lambda: any("I will inspect the tree.\nThen run the tests." in detail for detail in details), "content blocks flatten with newline")
    ctx.check(lambda: any(detail == "use make -j4" or detail == "focus on parser.rs" for detail in details), "human line present")
    ctx.check(lambda: any(detail.startswith("[agent-1] $ cargo test -p limes-session") for detail in details), "agent exec is prefixed")
    ctx.check(lambda: any("stopped early" in detail for detail in details), "stopped_early is annotated")
    ctx.check(lambda: any("boom" in detail for detail in details), "failed task error is shown")
    ctx.check(lambda: [event.get("seq") for event in events] == list(range(len(events))), "seq is contiguous")
    ctx.check(lambda: any(event.get("at") == "epoch:210" for event in events), "exec ts becomes at epoch:<n>")

    # A legacy session with only transcript.json and a torn ledger still renders.
    ctx.write("sessions/legacy/meta.json", compact_json(standard_meta("legacy", status="done")))
    ctx.write("sessions/legacy/transcript.json", TRANSCRIPT)
    ctx.write("sessions/legacy/log/tasks/index.jsonl", 'not-json\n{"event":"start"}\n{"id":1,"event":"start","kind":"shell","at":"x"}\n')
    legacy = ctx.get("events legacy", "/api/sessions/legacy/events", token=TOKEN, expect_status=200)
    legacy_events = legacy.json_or(None)
    ctx.check(lambda: isinstance(legacy_events, list) and len(legacy_events) == 7, "legacy transcript + one valid ledger event")
    ctx.check(lambda: legacy_events[-1].get("kind") == "task", "torn ledger lines are skipped")


@case("sessions_launch_only_list", "read", "launch records merge into the list and detail, ordered by recorded time", env=token_env())
def sessions_launch_only_list(ctx):
    # No launcher configured: launch-only rows derive their state from the record
    # alone (stopped marker wins; otherwise the noop backend cannot answer -> unknown).
    ctx.append_launch(launch_record("launch-other", ts=700, owner="alice", task="alice launch"))
    ctx.append_launch(launch_record("launch-anon", ts=600, task="anonymous launch"))
    ctx.append_launch(launch_record("launch-old", ts=500, owner="person", task="old launch"))
    ctx.append_launch(
        launch_record(
            "launch-stopped",
            ts=450,
            backend="k8s",
            owner="person",
            task="stopped pod",
            stopped_at=480,
        )
    )
    ctx.append_launch(launch_record("../bad", ts=800, owner="person"))
    ctx.write_session("meta-a", meta=standard_meta("meta-a", status="done", started="epoch:550"))
    ctx.write_session("meta-b", meta=standard_meta("meta-b", status="running", started="epoch:650"))
    ctx.write("launches.jsonl", ctx.read("launches.jsonl") + "torn-line\n")

    response = ctx.get(
        "list with launch records",
        "/api/sessions",
        token=TOKEN,
        expect_status=200,
    )
    rows = response.json_or(None)
    ctx.check(lambda: isinstance(rows, list), "list is an array")
    ctx.check(
        lambda: [row.get("session") for row in rows]
        == ["launch-other", "meta-b", "launch-anon", "meta-a", "launch-old", "launch-stopped"],
        f"launch rows merge by time: {[row.get('session') for row in rows]}",
    )
    by_id = {row.get("session"): row for row in rows}
    ctx.check(lambda: by_id["launch-other"].get("owner") == "alice", "launch owner is shown")
    ctx.check(lambda: by_id["launch-other"].get("status") == "unknown", "noop backend derives unknown")
    ctx.check(lambda: by_id["launch-stopped"].get("status") == "stopped", "stop marker derives stopped")
    ctx.check(lambda: by_id["launch-anon"].get("owner") is None, "ownerless launch has null owner")
    ctx.check(lambda: by_id["meta-b"].get("status") == "stopped", "stale running meta derives stopped")

    detail = ctx.get("detail launch-only local", "/api/sessions/launch-other", token=TOKEN, expect_status=200)
    body = detail.json_or({})
    ctx.check(lambda: body.get("session") == "launch-other", "launch-only detail session")
    ctx.check(lambda: body.get("task") == "alice launch", "launch-only detail task comes from the record")
    ctx.check(lambda: body.get("started") == "epoch:700", "launch-only started comes from ts")
    ctx.check(lambda: body.get("backend") == "local", "backend from record")
    ctx.check(lambda: body.get("owner") == "alice", "owner from record")
    ctx.check(lambda: body.get("status") == "unknown", "status unknown without a backend answer")
    ctx.check(
        lambda: body.get("capabilities") == {"send_message": True, "stop_command": False, "stop_session": False},
        "launch-only capabilities (no launcher configured)",
    )
    stopped = ctx.get("detail launch-only stopped", "/api/sessions/launch-stopped", token=TOKEN, expect_status=200)
    stopped_body = stopped.json_or({})
    ctx.check(lambda: stopped_body.get("status") == "stopped", "stopped marker detail status")
    ctx.check(
        lambda: stopped_body.get("capabilities") == {"send_message": False, "stop_command": False, "stop_session": False},
        "stopped k8s launch without a human claim cannot be messaged",
    )
    ctx.get(
        "detail launch record with invalid id is invisible",
        "/api/sessions/launch-ghost",
        token=TOKEN,
        expect_status=404,
    )
    # A launch-only launch has no local state, so events are an empty timeline.
    ctx.get("events launch-only", "/api/sessions/launch-other/events", token=TOKEN, expect_status=200, expect_json=[])


# --- static files -------------------------------------------------------------------------

@case("static_ui_built", "read", "the built UI is served publicly with the right headers and MIME types", env=token_env())
def static_ui_built(ctx):
    ctx.write_ui()
    ctx.write(".env", "SECRET-SENTINEL=do-not-serve\n")
    ctx.write("outside/secret.txt", "OUTSIDE-UI-SECRET\n")
    ctx.write("ui-dist/assets/extra.txt", "extra asset\n")
    ctx.write("ui-dist/app.wasm", "not-really-wasm")
    ctx.write("ui-dist/noext", "opaque")
    ctx.write("ui-dist/.hidden", "HIDDEN-SENTINEL\n")
    ctx.symlink("ui-dist/escape.txt", "../outside/secret.txt")

    index = ctx.get(
        "GET /",
        "/",
        expect_status=200,
        expect_headers={
            "content-type": "text/html; charset=utf-8",
            "x-content-type-options": "nosniff",
            "cache-control": "no-cache",
        },
    )
    ctx.check(lambda: index.text() == UI_INDEX, "GET / serves index.html verbatim")
    app = ctx.get(
        "GET /app.js",
        "/app.js",
        expect_status=200,
        expect_headers={
            "content-type": "text/javascript; charset=utf-8",
            "x-content-type-options": "nosniff",
            "cache-control": "no-cache",
        },
    )
    ctx.check(lambda: app.text() == UI_APP_JS, "GET /app.js serves the module verbatim")
    ctx.get("GET / with wrong token", "/", token="wrong", expect_status=200)
    ctx.get("GET /index.html", "/index.html", expect_status=200, expect_headers={"content-type": "text/html; charset=utf-8"})
    ctx.get("GET / with query", "/?v=1", expect_status=200)
    ctx.get(
        "GET /assets/extra.txt",
        "/assets/extra.txt",
        expect_status=200,
        expect_headers={"content-type": "text/plain; charset=utf-8", "x-content-type-options": "nosniff"},
    )
    ctx.get("GET /app.wasm", "/app.wasm", expect_status=200, expect_headers={"content-type": "application/wasm"})
    ctx.get("GET /noext", "/noext", expect_status=200, expect_headers={"content-type": "application/octet-stream"})
    missing = ctx.get(
        "GET missing asset",
        "/missing.js",
        token=TOKEN,
        expect_status=404,
        expect_headers={"content-type": "text/plain; charset=utf-8"},
    )
    ctx.check(lambda: missing.text() == "not found: /missing.js\n", "missing asset body")
    ctx.get("GET missing asset no token", "/missing.js", expect_status=404)
    ctx.get("GET /api with token", "/api", token=TOKEN, expect_status=404, expect_json={"error": "no such endpoint"})
    ctx.get("GET /api/health no token", "/api/health", expect_status=200)


@case("static_traversal", "read", "static paths and hidden files cannot escape the UI directory", env=token_env(), unix_only=True)
def static_traversal(ctx):
    ctx.write_ui()
    ctx.write(".env", "SECRET-SENTINEL=do-not-serve\n")
    ctx.write("Cargo.toml", "[package]\nname = \"limes\"\n")
    ctx.write("outside/secret.txt", "OUTSIDE-UI-SECRET\n")
    ctx.write("ui-dist/.hidden", "HIDDEN-SENTINEL\n")
    ctx.symlink("ui-dist/escape.txt", "../outside/secret.txt")
    paths = [
        "/../Cargo.toml",
        "/%2e%2e/Cargo.toml",
        "/..%2fCargo.toml",
        "/assets/../../Cargo.toml",
        "/.env",
        "//etc/passwd",
        "/%2e%2e%2f%2e%2e%2fetc%2fpasswd",
        "/.hidden",
        "/escape.txt",
        "/ui-dist/../Cargo.toml",
        "/%2e%2e%2fCargo.toml",
    ]
    for index, path in enumerate(paths):
        response = ctx.get(
            f"traversal {path}",
            path,
            token=TOKEN,
            expect_status=(400, 404),
        )
        ctx.check(
            lambda response=response: not any(
                sentinel in response.text()
                for sentinel in ("[package]", "SECRET-SENTINEL", "OUTSIDE-UI-SECRET", "HIDDEN-SENTINEL")
            ),
            f"GET {path} must not read outside the UI directory",
        )
        ctx.check(
            lambda response=response: response.header("content-type") == "text/plain; charset=utf-8",
            f"GET {path} refusal is plain text",
        )
    ctx.get("GET / still serves index", "/", expect_status=200)
    ctx.get("GET /app.js still serves", "/app.js", expect_status=200)


@case("static_ui_missing", "read", "a missing UI build answers one line on / and 404 for assets", env=token_env())
def static_ui_missing(ctx):
    response = ctx.get(
        "GET / no UI",
        "/",
        expect_status=200,
        expect_headers={"content-type": "text/plain; charset=utf-8"},
        expect_body_contains=["no UI build", "just ui", "/api/*"],
    )
    ctx.check(lambda: len(response.text().splitlines()) == 1, "the no-UI note is one line")
    ctx.get("GET / no UI with token", "/", token=TOKEN, expect_status=200)
    ctx.get(
        "GET /app.js no UI",
        "/app.js",
        token=TOKEN,
        expect_status=404,
        expect_headers={"content-type": "text/plain; charset=utf-8"},
        expect_body_contains="no UI build",
    )
    ctx.get("GET /app.js no UI no token", "/app.js", expect_status=404)
    ctx.get("GET /api/sessions no token no UI", "/api/sessions", expect_status=401)
    ctx.get("GET /API/sessions no UI", "/API/sessions", expect_status=404, expect_body_contains="no UI build")


# --- ids and traversal --------------------------------------------------------------------

@case("session_ids_traversal", "read", "malformed and escaping session ids are refused without reading outside", env=token_env(), unix_only=True)
def session_ids_traversal(ctx):
    ctx.write_session("demo")
    ctx.write(
        "outside/evil/transcript.json",
        '[{"role":"assistant","content":"TOP-SECRET-SENTINEL"}]',
    )
    ctx.write("outside/evil/meta.json", compact_json(standard_meta("outside-evil")))
    ctx.symlink("sessions/escape", "../outside/evil")
    paths = [
        "/api/sessions/..%2f..%2fetc/events",
        "/api/sessions/..%2F..%2Foutside%2Fevil/events",
        "/api/sessions/..%2Foutside%2Fevil",
        "/api/sessions/%2e%2e/events",
        "/api/sessions/../outside/evil/events",
        "/api/sessions/..",
        "/api/sessions//events",
        "/api/sessions/",
        "/api/sessions/demo%2Fevents/events",
        "/api/sessions/%00/events",
        "/api/sessions/escape",
        "/api/sessions/escape/events",
    ]
    for path in paths:
        response = ctx.get(f"GET {path}", path, token=TOKEN, expect_status=(400, 404))
        ctx.check(lambda response=response: "TOP-SECRET-SENTINEL" not in response.text(), f"GET {path} must not leak sentinel")
    escape = ctx.get("GET symlinked session detail", "/api/sessions/escape", token=TOKEN, expect_status=400)
    ctx.check(lambda: "outside the sessions root" in escape.text(), "symlinked session directory is refused as outside")
    for path, body in [
        ("/api/sessions/..%2f..%2fetc/messages", {"text": "hi"}),
        ("/api/sessions/..%2f..%2fetc/stop", "{}"),
        ("/api/sessions/escape/messages", {"text": "hi"}),
        ("/api/sessions/escape/stop", "{}"),
    ]:
        ctx.post_json(
            f"POST {path}",
            path,
            body,
            token=TOKEN,
            expect_status=(400, 404),
        )
    ctx.get("GET real session still works", "/api/sessions/demo", token=TOKEN, expect_status=200)
    ctx.check(lambda: ctx.read("sessions/demo/transcript.json") == TRANSCRIPT, "transcript was not touched")


# --- writes: messages ---------------------------------------------------------------------

@case("messages_write", "write", "a message appends one line to human/inbox.jsonl and refuses malformed text", env=token_env())
def messages_write(ctx):
    ctx.write_session("demo")
    ctx.mkdir("sessions/bare")
    ctx.write("sessions/bare/transcript.json", TRANSCRIPT)
    ctx.post_json("message valid 1", "/api/sessions/demo/messages", {"text": "please run the tests"}, token=TOKEN, expect_status=200, expect_json={"ok": True})
    ctx.post_json("message valid 2", "/api/sessions/demo/messages", {"text": "and then stop"}, token=TOKEN, expect_status=200)
    ctx.post_json("message padded", "/api/sessions/demo/messages", {"text": "  padded  "}, token=TOKEN, expect_status=200)
    ctx.post_json("message unicode", "/api/sessions/demo/messages", {"text": "héllo 🌍"}, token=TOKEN, expect_status=200)
    ctx.post_json(
        "message with extra field",
        "/api/sessions/demo/messages",
        {"text": "with extra", "unknown": 1},
        token=TOKEN,
        expect_status=200,
    )
    malformed = [
        ("empty text", '{"text":""}'),
        ("blank text", '{"text":"   "}'),
        ("newline", '{"text":"two\\nlines"}'),
        ("carriage return", '{"text":"carriage\\rreturn"}'),
        ("missing text", "{}"),
        ("not json", "this is not JSON"),
        ("text is number", '{"text":42}'),
        ("text is null", '{"text":null}'),
        ("array body", "[]"),
    ]
    for label, body in malformed:
        ctx.post_json(
            f"message malformed {label}",
            "/api/sessions/demo/messages",
            body,
            token=TOKEN,
            expect_status=400,
            expect_error_contains=None,
        )
    # Unknown session: a valid body is 404; a malformed body is 400 (validation first).
    ctx.post_json(
        "message unknown session",
        "/api/sessions/nope/messages",
        {"text": "hello"},
        token=TOKEN,
        expect_status=404,
        expect_error_contains='no session with id "nope"',
    )
    ctx.post_json(
        "message unknown session malformed",
        "/api/sessions/nope/messages",
        '{"text":""}',
        token=TOKEN,
        expect_status=400,
    )
    # A directory with no meta still accepts through the session's own human channel.
    ctx.post_json("message bare directory", "/api/sessions/bare/messages", {"text": "bare hello"}, token=TOKEN, expect_status=200)

    expected_demo = (
        "please run the tests\nand then stop\n  padded  \nhéllo 🌍\nwith extra\n"
    )
    ctx.check(
        lambda: ctx.read("sessions/demo/human/inbox.jsonl") == expected_demo,
        f"demo inbox content: {ctx.read('sessions/demo/human/inbox.jsonl')!r}",
    )
    ctx.check(lambda: ctx.read("sessions/demo/inbox.jsonl") is None, "legacy inbox location is not written")
    ctx.check(lambda: ctx.read("sessions/bare/human/inbox.jsonl") == "bare hello\n", "bare session inbox")
    ctx.check(lambda: ctx.read("sessions/demo/transcript.json") == TRANSCRIPT, "transcript is never touched")
    ctx.check(lambda: ctx.read("sessions/demo/meta.json") is not None, "meta remains")


@case(
    "messages_idempotent",
    "write",
    "a message request_id makes retries replay without a second inbox line; keys are per session",
    env=token_env(),
)
def messages_idempotent(ctx):
    ctx.write_session("demo")
    ctx.mkdir("sessions/bare")
    ctx.write("sessions/bare/transcript.json", TRANSCRIPT)
    # No key: unchanged behaviour.
    ctx.post_json(
        "message plain",
        "/api/sessions/demo/messages",
        {"text": "first"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True},
    )
    # First keyed message: accepted, sidecar records the key.
    ctx.post_json(
        "message keyed one",
        "/api/sessions/demo/messages",
        {"text": "keyed one", "request_id": "msg-1"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True},
    )
    # Identical retry: replay, no append, no continue, no audit row.
    ctx.post_json(
        "message keyed one replay",
        "/api/sessions/demo/messages",
        {"text": "keyed one", "request_id": "msg-1"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True, "replayed": True},
    )
    # A second key is a new intent and appends.
    ctx.post_json(
        "message keyed two",
        "/api/sessions/demo/messages",
        {"text": "keyed two", "request_id": "msg-2"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True},
    )
    # Invalid keys are 400 and change neither the inbox nor the sidecar.
    invalid = [
        ("blank request id", {"text": "refused blank", "request_id": "   "}, ["request_id must not be blank"]),
        ("non-string request id", {"text": "refused type", "request_id": 7}, ["request_id: invalid type", "expected a string"]),
        ("oversized request id", {"text": "refused long", "request_id": "k" * 129}, ["request_id must be at most 128 bytes"]),
    ]
    for label, body, contains in invalid:
        response = ctx.post_json(
            f"message {label}",
            "/api/sessions/demo/messages",
            body,
            token=TOKEN,
            expect_status=400,
            expect_error_contains=contains,
        )
        error = response.json_or({}).get("error") or ""
        ctx.check(
            lambda error=error, contains=contains: all(needle in error for needle in contains),
            f"{label} is refused with the create wording: {error!r}",
        )
    # The same key on another session is independent: its own sidecar, its own append.
    ctx.post_json(
        "message other session keyed",
        "/api/sessions/bare/messages",
        {"text": "other session", "request_id": "msg-1"},
        token=TOKEN,
        expect_status=200,
        expect_json={"ok": True},
    )
    demo_inbox = ctx.read("sessions/demo/human/inbox.jsonl")
    ctx.check(
        lambda: demo_inbox == "first\nkeyed one\nkeyed two\n",
        f"demo inbox has exactly the three accepted lines: {demo_inbox!r}",
    )
    ctx.check(
        lambda: len((demo_inbox or "").splitlines()) == 3,
        f"replay and refused keys appended nothing: {len((demo_inbox or '').splitlines())} lines",
    )
    demo_requests = ctx.read("sessions/demo/human/requests.jsonl")
    ctx.check(
        lambda: demo_requests == '{"request_id":"msg-1"}\n{"request_id":"msg-2"}\n',
        f"demo sidecar records exactly the two accepted keys: {demo_requests!r}",
    )
    ctx.check(
        lambda: len((demo_requests or "").splitlines()) == 2,
        f"sidecar has two lines: {len((demo_requests or '').splitlines())}",
    )
    bare_inbox = ctx.read("sessions/bare/human/inbox.jsonl")
    bare_requests = ctx.read("sessions/bare/human/requests.jsonl")
    ctx.check(lambda: bare_inbox == "other session\n", f"bare inbox: {bare_inbox!r}")
    ctx.check(
        lambda: bare_requests == '{"request_id":"msg-1"}\n',
        f"bare sidecar is independent: {bare_requests!r}",
    )
    ctx.check(lambda: ctx.read("sessions/demo/transcript.json") == TRANSCRIPT, "transcript is never touched")
    ctx.check(lambda: ctx.read("sessions/demo/meta.json") is not None, "meta remains")


@case("messages_limits", "write", "message text limit is 64 KiB by bytes; oversized or empty bodies are refused", env=token_env())
def messages_limits(ctx):
    ctx.write_session("demo")
    exact = "a" * 65536
    over = "a" * 65537
    ctx.post_json("message exact 64KiB", "/api/sessions/demo/messages", {"text": exact}, token=TOKEN, expect_status=200)
    ctx.post_json(
        "message over 64KiB",
        "/api/sessions/demo/messages",
        {"text": over},
        token=TOKEN,
        expect_status=413,
        expect_error_contains=["at most", "65536"],
    )
    ctx.post_json(
        "message multibyte over 64KiB",
        "/api/sessions/demo/messages",
        {"text": "é" * 32769},
        token=TOKEN,
        expect_status=413,
    )
    ctx.post_json(
        "message newline over 64KiB",
        "/api/sessions/demo/messages",
        {"text": exact + "\n"},
        token=TOKEN,
        expect_status=400,
        expect_error_contains="newlines",
    )
    ctx.post(
        "message empty request body",
        "/api/sessions/demo/messages",
        token=TOKEN,
        expect_status=400,
    )
    big_malformed = "x" * 70000
    ctx.post_json(
        "message huge non-JSON body",
        "/api/sessions/demo/messages",
        big_malformed,
        token=TOKEN,
        expect_status=400,
    )
    inbox = ctx.read("sessions/demo/human/inbox.jsonl")
    ctx.check(lambda: inbox == exact + "\n", "only the exactly-64KiB message reached the inbox")


# --- writes: stop -------------------------------------------------------------------------

class _Lock:
    def __init__(self, path):
        self.file = open(path, "r+")
        fcntl.flock(self.file.fileno(), fcntl.LOCK_EX)

    def release(self):
        fcntl.flock(self.file.fileno(), fcntl.LOCK_UN)
        self.file.close()


def _spawn_sleep(argv0: str, seconds: str = "60"):
    sleep = shutil.which("sleep") or "/bin/sleep"
    proc = subprocess.Popen([argv0, seconds], executable=sleep, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # Wait until /proc/<pid>/cmdline shows argv0, as the Rust harness does.
    if os.path.exists("/proc/self/cmdline"):
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            try:
                raw = open(f"/proc/{proc.pid}/cmdline", "rb").read()
            except OSError:
                raw = b""
            if raw.split(b"\x00")[0] == argv0.encode():
                break
            time.sleep(0.01)
    return proc


# The append-only launch and console-audit logs moved into <home>/console.db
# (SQLite WAL).  Seeding still goes through the legacy JSONL files before
# startup, and the console's one-time importer consumes them; reads come from
# the DB tables.  The helper keeps its historical name so the case bodies read
# the same, and dispatches the two legacy log names to their DB tables.
_LEGACY_LOG_TABLES = {
    "launches.jsonl": "launches",
    "console-audit.jsonl": "console_audit",
}


def _wait_jsonl_rows(ctx, rel: str):
    table = _LEGACY_LOG_TABLES.get(rel)
    if table is not None:
        return ctx.db_rows(table)
    text = ctx.read(rel) or ""
    rows = []
    for line in text.splitlines():
        if line.strip():
            try:
                rows.append(json.loads(line))
            except Exception:
                rows.append({"_raw": line})
    return rows


@case("stop_soft", "write", "stop signals SIGUSR1 to the host in host.pid; missing/malformed/stale is 409", env=token_env(), unix_only=True)
def stop_soft(ctx):
    ctx.write_session("demo")
    victim = None
    host = None
    try:
        ctx.post_json(
            "stop unknown session",
            "/api/sessions/nope/stop",
            "{}",
            token=TOKEN,
            expect_status=404,
            expect_error_contains='no session with id "nope"',
        )
        ctx.post_json(
            "stop without host.pid",
            "/api/sessions/demo/stop",
            "{}",
            token=TOKEN,
            expect_status=409,
            expect_error_contains=["no running host", "host.pid"],
        )
        ctx.write("sessions/demo/host.pid", "not-a-pid\n")
        ctx.post_json(
            "stop malformed host.pid",
            "/api/sessions/demo/stop",
            "{}",
            token=TOKEN,
            expect_status=409,
            expect_error_contains="does not name a process id",
        )
        victim = _spawn_sleep("victim")
        ctx.write("sessions/demo/host.pid", f"{victim.pid}\n")
        ctx.post_json(
            "stop stale pid",
            "/api/sessions/demo/stop",
            "{}",
            token=TOKEN,
            expect_status=409,
            expect_error_contains=["stale", "not a running limes host"],
        )
        ctx.check(lambda: victim.poll() is None, "a stale pid must not be signalled")
        victim.kill()
        victim.wait(timeout=3)
        victim = None

        host = _spawn_sleep("limes")
        ctx.write("sessions/demo/host.pid", f"{host.pid}\n")
        response = ctx.post_json(
            "stop live host",
            "/api/sessions/demo/stop",
            "{}",
            token=TOKEN,
            expect_status=200,
            expect_json={"ok": True},
        )
        signalled = False
        try:
            host.wait(timeout=3.0)
            signalled = host.returncode == -signal.SIGUSR1
        except subprocess.TimeoutExpired:
            host.kill()
            host.wait(timeout=3)
        ctx.observe("host_terminated_by_sigusr1", signalled)
        ctx.check(lambda: signalled, "stop must deliver SIGUSR1 to the published host")
        ctx.check(lambda: not ctx.path("sessions/demo/stop").exists(), "stop must not create a stop file")
        ctx.check(lambda: ctx.read("sessions/demo/transcript.json") == TRANSCRIPT, "stop does not edit the transcript")
        ctx.post_json(
            "stop after host exited",
            "/api/sessions/demo/stop",
            "{}",
            token=TOKEN,
            expect_status=409,
            expect_error_contains="stale",
        )
        rows = _wait_jsonl_rows(ctx, "console-audit.jsonl")
        ctx.check(
            lambda: [(row.get("action"), row.get("ok")) for row in rows]
            == [("stop", False), ("stop", False), ("stop", False), ("stop", True), ("stop", False)],
            f"audit rows for stop attempts: {rows}",
        )
    finally:
        for proc in (victim, host):
            if proc is not None and proc.poll() is None:
                proc.kill()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    pass


# --- retention ----------------------------------------------------------------------------

@case("retention_disabled", "retention", "retention report and prune with days=0: nothing is a candidate or removed", env=token_env())
def retention_disabled(ctx):
    ctx.write_session("old-run")
    ctx.write("ephemeral/old-run/work/seed.txt", "copy")
    ctx.write("ephemeral/young-run/work/seed.txt", "copy")
    ctx.write("ephemeral/stray.txt", "not a workspace copy")
    ctx.age_tree("ephemeral/old-run", OLD_MTIME)
    report = ctx.get("retention report disabled", "/api/retention", token=TOKEN, expect_status=200)
    body = report.json_or({})
    ctx.check(lambda: body.get("days") == 0, "days is 0")
    ctx.check(lambda: body.get("enabled") is False, "enabled is false")
    ctx.check(lambda: body.get("candidates") == [], "no candidates when disabled")
    ctx.check(lambda: body.get("root") == str(ctx.path("ephemeral")), "root is <home>/ephemeral")
    ctx.check(lambda: abs(body.get("cutoff", 0) - time.time()) <= 5, "disabled cutoff is now")
    prune = ctx.post_json("retention prune disabled", "/api/retention/prune", "{}", token=TOKEN, expect_status=200)
    pruned = prune.json_or({})
    ctx.check(lambda: pruned.get("removed") == [], "nothing removed when disabled")
    ctx.check(lambda: pruned.get("bytes_freed") == 0, "no bytes freed when disabled")
    ctx.check(lambda: pruned.get("errors") == [], "no errors")
    ctx.check(lambda: ctx.path("ephemeral/old-run").is_dir(), "old copy survives when disabled")
    ctx.check(lambda: ctx.path("ephemeral/young-run").is_dir(), "young copy survives when disabled")
    ctx.check(lambda: ctx.path("sessions/old-run/meta.json").is_file(), "session record survives")


@case(
    "retention_enabled",
    "retention",
    "retention lists and removes only aged ephemeral copies; sessions, young copies and strays stay",
    env=token_env(LIMES_RETENTION_DAYS="30"),
    unix_only=True,
)
def retention_enabled(ctx):
    ctx.write_session("old-run")
    ctx.write_session("kept-session")
    ctx.write("ephemeral/young-run/work/seed.txt", "copy")
    # First request starts the server; its startup sweep runs on an empty
    # ephemeral root.  Aged entries are created after startup so the assertion
    # does not race that initial sweep.
    first = ctx.get("retention report initially empty", "/api/retention", token=TOKEN, expect_status=200)
    ctx.check(lambda: first.json_or({}).get("candidates") == [], "nothing old before fixtures are planted")
    time.sleep(0.2)

    ctx.write("ephemeral/old-run/work/seed.txt", "copy")
    ctx.write("ephemeral/old-empty/placeholder", "")
    ctx.remove("ephemeral/old-empty/placeholder")
    ctx.mkdir("ephemeral/old-empty")
    ctx.write("ephemeral/.hidden/work/seed.txt", "hidden")
    ctx.write("ephemeral/stray.txt", "stray")
    ctx.symlink("ephemeral/old-link", "../sessions")
    ctx.age_tree("ephemeral/old-run", OLD_MTIME)
    ctx.age_tree("ephemeral/old-empty", OLD_MTIME)
    ctx.age_tree("ephemeral/old-link", OLD_MTIME)
    ctx.age_tree("ephemeral/.hidden", OLD_MTIME)
    ctx.observe("ephemeral_before_prune", sorted(os.listdir(ctx.path("ephemeral"))))

    report = ctx.get("retention report", "/api/retention", token=TOKEN, expect_status=200)
    body = report.json_or({})
    ctx.check(lambda: body.get("days") == 30 and body.get("enabled") is True, "configured threshold is reported")
    ctx.check(lambda: abs(body.get("cutoff", 0) - (time.time() - 30 * 86400)) <= 5, "cutoff is now - 30 days")
    candidates = body.get("candidates") if isinstance(body, dict) else None
    ctx.check(lambda: isinstance(candidates, list), "candidates is an array")
    ctx.check(lambda: [c.get("session") for c in candidates] == ["old-empty", "old-link", "old-run"], f"candidates: {candidates}")
    ctx.check(lambda: [c.get("path") for c in candidates] == ["ephemeral/old-empty", "ephemeral/old-link", "ephemeral/old-run"], "candidate paths")
    ctx.check(lambda: candidates[2].get("bytes") == 4, "old-run apparent bytes")
    ctx.check(lambda: candidates[0].get("bytes") == 0 and candidates[1].get("bytes") == 0, "empty and symlink count zero bytes")
    ctx.check(lambda: all(c.get("last_modified") == OLD_MTIME for c in candidates), "last_modified is the fixed fixture mtime")

    prune = ctx.post_json("retention prune", "/api/retention/prune", "{}", token=TOKEN, expect_status=200)
    pruned = prune.json_or({})
    ctx.check(lambda: pruned.get("removed") == ["old-empty", "old-link", "old-run"], f"removed: {pruned}")
    ctx.check(lambda: pruned.get("bytes_freed") == 4, "bytes freed")
    ctx.check(lambda: pruned.get("errors") == [], "no errors")
    ctx.check(lambda: not ctx.path("ephemeral/old-run").exists(), "old copy removed")
    ctx.check(lambda: not ctx.path("ephemeral/old-empty").exists(), "empty old copy removed")
    ctx.check(lambda: not ctx.path("ephemeral/old-link").exists() and not ctx.path("ephemeral/old-link").is_symlink(), "old symlink unlinked")
    ctx.check(lambda: ctx.path("ephemeral/young-run").is_dir(), "young copy stays")
    ctx.check(lambda: ctx.path("ephemeral/.hidden").is_dir(), "hidden entry stays")
    ctx.check(lambda: ctx.path("ephemeral/stray.txt").is_file(), "stray file stays")
    ctx.check(lambda: ctx.path("sessions/old-run/meta.json").is_file(), "session record is never pruned")
    ctx.check(lambda: ctx.path("sessions/old-run/transcript.json").is_file(), "transcript is never pruned")
    ctx.check(lambda: ctx.path("sessions/kept-session/meta.json").is_file(), "symlink target sessions intact")
    ctx.observe("ephemeral_after_prune", sorted(os.listdir(ctx.path("ephemeral"))))

    second = ctx.get("retention report after prune", "/api/retention", token=TOKEN, expect_status=200)
    ctx.check(lambda: second.json_or({}).get("candidates") == [], "nothing eligible after prune")
    again = ctx.post_json("retention prune again", "/api/retention/prune", "{}", token=TOKEN, expect_status=200)
    ctx.check(lambda: again.json_or({}).get("removed") == [], "prune is idempotent")


# --- tool artifacts -----------------------------------------------------------------------

@case(
    "tools_artifacts",
    "read",
    "GET /api/tools lists DB registry artifact metadata, omits non-artifact servers, and keeps auth/405/404 rules",
    env=token_env(),
)
def tools_artifacts(ctx):
    # The person creates a write-only secret and the MCP servers through the API; no
    # operator registry/secret file is read (ADR 0035). The console stores the secret
    # under its secret dir (outside the state home in this harness), never in console.db.
    secret = ctx.post_json(
        "create MCP secret",
        "/api/secrets",
        {"kind": "mcp", "label": "limes_tools_token", "value": "sentinel-mcp-credential"},
        token=TOKEN,
        expect_status=201,
    )
    secret_id = (secret.json_or({}) or {}).get("secret", {}).get("id", "")
    ctx.check(
        lambda: isinstance(secret_id, str) and secret_id.startswith("sec_") and len(secret_id) == 28,
        f"the created secret id has the sec_<24hex> shape: {secret_id!r}",
    )
    ctx.post_json(
        "create artifact server limes_tools",
        "/api/mcp-servers",
        {
            "name": "limes_tools",
            "url": "http://127.0.0.1:19999/mcp",
            "auth_header": "Authorization",
            "credential_ref": secret_id,
            "tools": [
                {
                    "name": "hello_tool",
                    "description": "hello",
                    "inputSchema": {"type": "object", "properties": {}},
                }
            ],
            "sessions": ["session-a"],
            "artifact": {
                "name": "hello_tool",
                "version": "0.1.0",
                "description": "A tiny tool artifact used by the offline tests",
                "runtime": "moonrun-v1",
                "inputSchema": {"type": "object", "properties": {}},
                "permissions": {
                    "fs": {"read": [], "write": []},
                    "net": {"dns": [], "connect": [], "bind": []},
                    "env": {"from_host": [], "required_from_host": [], "set": {}},
                    "process": {"spawn": False},
                },
                "sourceSha256": "a" * 64,
                "wasmSha256": "b" * 64,
                "visibility": "shared",
            },
        },
        token=TOKEN,
        expect_status=201,
    )
    ctx.post_json(
        "create artifact server chat_srv",
        "/api/mcp-servers",
        {
            "name": "chat_srv",
            "url": "http://127.0.0.1:19998/mcp",
            "auth_header": "",
            "tools": [{"name": "chat", "description": "chat", "inputSchema": {}}],
            "sessions": ["session-b"],
            "artifact": {
                "name": "chat_tool",
                "version": "0.2.0",
                "description": "",
                "runtime": "moonrun-v1",
                "sourceSha256": "c" * 64,
                "wasmSha256": "d" * 64,
                "visibility": "session",
            },
        },
        token=TOKEN,
        expect_status=201,
    )
    # A server without artifact metadata is a plain MCP server: it is not listed by the
    # artifact view (GET /api/tools), which only covers entries carrying an artifact.
    ctx.post_json(
        "create non-artifact server legacy",
        "/api/mcp-servers",
        {
            "name": "legacy",
            "url": "http://127.0.0.1:19997/mcp",
            "auth_header": "",
            "tools": [{"name": "legacy_tool", "description": "legacy", "inputSchema": {}}],
        },
        token=TOKEN,
        expect_status=201,
    )

    expected = {
        "tools": [
            {
                "name": "chat_tool",
                "version": "0.2.0",
                "description": "",
                "runtime": "moonrun-v1",
                "inputSchema": {},
                "permissions": {},
                "sourceSha256": "c" * 64,
                "wasmSha256": "d" * 64,
                "visibility": "session",
                "server": "chat_srv",
                "allowedSessions": ["session-b"],
            },
            {
                "name": "hello_tool",
                "version": "0.1.0",
                "description": "A tiny tool artifact used by the offline tests",
                "runtime": "moonrun-v1",
                "inputSchema": {"type": "object", "properties": {}},
                "permissions": {
                    "fs": {"read": [], "write": []},
                    "net": {"dns": [], "connect": [], "bind": []},
                    "env": {"from_host": [], "required_from_host": [], "set": {}},
                    "process": {"spawn": False},
                },
                "sourceSha256": "a" * 64,
                "wasmSha256": "b" * 64,
                "visibility": "shared",
                "server": "limes_tools",
                "allowedSessions": ["session-a"],
            },
        ]
    }
    ctx.get(
        "no token GET /api/tools",
        "/api/tools",
        expect_status=401,
        expect_json={"error": "missing or invalid bearer token"},
        expect_headers={"content-type": "application/json", "www-authenticate": "Bearer"},
    )
    ctx.get(
        "GET /api/tools",
        "/api/tools",
        token=TOKEN,
        expect_status=200,
        expect_json=expected,
        expect_headers={"content-type": "application/json"},
    )
    ctx.get(
        "GET /api/tools with query",
        "/api/tools?x=1",
        token=TOKEN,
        expect_status=200,
        expect_json=expected,
    )
    ctx.request("HEAD /api/tools", "HEAD", "/api/tools", token=TOKEN, expect_status=200)
    ctx.post(
        "POST /api/tools",
        "/api/tools",
        token=TOKEN,
        expect_status=405,
        expect_headers={"allow": "GET,HEAD"},
    )
    ctx.get(
        "GET /api/tools/nope",
        "/api/tools/nope",
        token=TOKEN,
        expect_status=404,
        expect_json={"error": "no such endpoint"},
        expect_headers={"content-type": "application/json"},
    )
    ctx.get(
        "GET /api/tools/",
        "/api/tools/",
        token=TOKEN,
        expect_status=404,
        expect_json={"error": "no such endpoint"},
        expect_headers={"content-type": "application/json"},
    )
    ctx.get("GET /api/sessions with tools registry", "/api/sessions", token=TOKEN, expect_status=200, expect_json=[])


@case(
    "tools_empty",
    "read",
    "GET /api/tools with no MCP registry is an empty list behind auth and method rules",
    env=token_env(),
)
def tools_empty(ctx):
    ctx.get(
        "no token GET /api/tools",
        "/api/tools",
        expect_status=401,
        expect_json={"error": "missing or invalid bearer token"},
        expect_headers={"content-type": "application/json", "www-authenticate": "Bearer"},
    )
    ctx.get(
        "GET /api/tools",
        "/api/tools",
        token=TOKEN,
        expect_status=200,
        expect_json={"tools": []},
        expect_headers={"content-type": "application/json"},
    )
    ctx.post(
        "POST /api/tools",
        "/api/tools",
        token=TOKEN,
        expect_status=405,
        expect_headers={"allow": "GET,HEAD"},
    )
    ctx.get(
        "GET /api/tools/",
        "/api/tools/",
        token=TOKEN,
        expect_status=404,
        expect_json={"error": "no such endpoint"},
        expect_headers={"content-type": "application/json"},
    )
