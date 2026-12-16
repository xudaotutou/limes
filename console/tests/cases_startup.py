"""Process-level startup cases: fail-closed configuration and the listening announcement."""

from __future__ import annotations

import re

from harness_lib import (
    TOKEN,
    case,
    token_env,
)


def _expect_failure(ctx, record, markers, description):
    ctx.check(lambda: record["failed"] is True, f"{description}: must exit non-zero")
    ctx.check(lambda: record["timed_out"] is False, f"{description}: must exit on its own, not hang")
    ctx.check(lambda: record["stdout_has_listening"] is False, f"{description}: must not announce a listener")
    for marker in markers:
        ctx.check(lambda marker=marker: record["markers"].get(marker) is True, f"{description}: stderr must contain {marker!r}")


@case("startup_fail_closed", "startup", "configuration errors fail closed with the variable named, before binding")
def startup_fail_closed(ctx):
    base = {"LIMES_HOME": "{HOME}"}
    scenarios = [
        (
            "missing token",
            {**base, "LIMES_CONSOLE_LISTEN": "127.0.0.1:0"},
            ["LIMES_CONSOLE_TOKEN", "openssl rand", "/api/health"],
        ),
        (
            "blank token",
            {**base, "LIMES_CONSOLE_TOKEN": "", "LIMES_CONSOLE_LISTEN": "127.0.0.1:0"},
            ["LIMES_CONSOLE_TOKEN", "empty", "openssl rand"],
        ),
        (
            "spaces token",
            {**base, "LIMES_CONSOLE_TOKEN": "   ", "LIMES_CONSOLE_LISTEN": "127.0.0.1:0"},
            ["LIMES_CONSOLE_TOKEN", "empty"],
        ),
        (
            "interior whitespace token",
            {**base, "LIMES_CONSOLE_TOKEN": "a b", "LIMES_CONSOLE_LISTEN": "127.0.0.1:0"},
            ["LIMES_CONSOLE_TOKEN", "whitespace"],
        ),
        (
            "invalid listen address",
            {**base, "LIMES_CONSOLE_TOKEN": TOKEN, "LIMES_CONSOLE_LISTEN": "localhost:18991"},
            ["LIMES_CONSOLE_LISTEN", "socket address"],
        ),
        (
            "invalid token user",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_CONSOLE_TOKEN_USER": "bad\nname",
            },
            ["LIMES_CONSOLE_TOKEN_USER", "control characters"],
        ),
        (
            "invalid launcher backend",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "bogus",
            },
            ["LIMES_LAUNCHER", "none", "local", "k8s"],
        ),
        (
            "local launcher without provider key",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "local",
            },
            ["LIMES_PROVIDER_KEY_FILE", "local"],
        ),
        (
            "k8s launcher without key source",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "k8s",
                "LIMES_LAUNCHER_CMD": "/bin/true",
            },
            ["LIMES_PROVIDER_KEY_FILE", "LIMES_LAUNCHER_KEY_SECRET", "k8s"],
        ),
        (
            "k8s launcher without kubectl",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "k8s",
                "LIMES_LAUNCHER_KEY_SECRET": "limes-credentials",
                "LIMES_LAUNCHER_CMD": "/nonexistent/kubectl",
            },
            ["kubectl", "LIMES_LAUNCHER_CMD"],
        ),
        (
            "k8s invalid pull policy",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "k8s",
                "LIMES_LAUNCHER_KEY_SECRET": "limes-credentials",
                "LIMES_LAUNCHER_CMD": "/bin/true",
                "LIMES_LAUNCHER_PULL_POLICY": "Bogus",
            },
            ["LIMES_LAUNCHER_PULL_POLICY", "Always", "IfNotPresent", "Never"],
        ),
        (
            "k8s invalid namespace",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "k8s",
                "LIMES_LAUNCHER_KEY_SECRET": "limes-credentials",
                "LIMES_LAUNCHER_CMD": "/bin/true",
                "LIMES_LAUNCHER_NAMESPACE": "Bad_NS",
            },
            ["LIMES_LAUNCHER_NAMESPACE"],
        ),
        (
            "k8s invalid key secret name",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "k8s",
                "LIMES_LAUNCHER_KEY_SECRET": "Bad_NS",
                "LIMES_LAUNCHER_CMD": "/bin/true",
            },
            ["LIMES_LAUNCHER_KEY_SECRET"],
        ),
        (
            "k8s invalid skills configmap",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER": "k8s",
                "LIMES_LAUNCHER_KEY_SECRET": "limes-credentials",
                "LIMES_LAUNCHER_CMD": "/bin/true",
                "LIMES_LAUNCHER_SKILLS_CONFIGMAP": "Bad_NS",
            },
            ["LIMES_LAUNCHER_SKILLS_CONFIGMAP"],
        ),
        (
            "invalid API style",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_LAUNCHER_API_STYLE": "OpenAI",
            },
            ["LIMES_LAUNCHER_API_STYLE", "openai", "anthropic", "auto"],
        ),
        (
            "invalid retention days",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_RETENTION_DAYS": "abc",
            },
            ["LIMES_RETENTION_DAYS"],
        ),
        (
            "negative session quota",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_MAX_SESSIONS_PER_OWNER": "-1",
            },
            ["LIMES_MAX_SESSIONS_PER_OWNER"],
        ),
        (
            "non-finite spend quota",
            {
                **base,
                "LIMES_CONSOLE_TOKEN": TOKEN,
                "LIMES_CONSOLE_LISTEN": "127.0.0.1:0",
                "LIMES_MAX_SPEND_USD_PER_OWNER": "nan",
            },
            ["LIMES_MAX_SPEND_USD_PER_OWNER"],
        ),
    ]
    for name, env, markers in scenarios:
        record = ctx.run_process(f"startup {name}", overrides=env, timeout=3.0, markers=markers)
        _expect_failure(ctx, record, markers, name)


@case("startup_announcement", "startup", "the listening line is flushed to a pipe before shutdown; health is reachable", env=token_env())
def startup_announcement(ctx):
    ctx.write_session("demo")
    record = ctx.observe_announcement("announcement", window=5.0)
    ctx.check(lambda: record["announcement_seen_before_stop"] is True, "the listening line must be visible before SIGTERM")
    line = record.get("announcement_line") or ""
    ctx.check(
        lambda: re.fullmatch(r"limes-console listening on http://127\.0\.0\.1:\d+", line) is not None,
        f"announcement line shape: {line!r}",
    )
    ctx.check(lambda: record["health_after_announcement"].get("status") == 200, "health answers after announcement")
    ctx.check(lambda: record["health_after_announcement"].get("body") == {"ok": True}, "health body")
    ctx.check(lambda: record["failed"] is False, "SIGTERM should drain cleanly with exit code 0")
    ctx.observe("token_leaked_in_stdout", TOKEN in record.get("_stdout", ""))
    ctx.check(lambda: TOKEN not in record.get("_stdout", ""), "the token is never printed")
    ctx.check(lambda: TOKEN not in record.get("_stderr", ""), "the token is never printed to stderr")
