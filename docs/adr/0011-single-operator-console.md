# ADR 0011 — The console is single-operator

Status: accepted
Date: 2026-12-16

## Context

The console shipped with a multi-user layer: three authentication modes (one shared token, a
trusted-proxy header, and an HS256 JWT from an SSO issuer), a proxy secret, JWT
issuer/audience/admin-role settings, per-owner session visibility hidden as 404, and
administrator-only retention endpoints. Quotas, retention and the console audit trail were
part of the same layer.

The runtime was never multi-user: one process runs one root session for one human task, and
the host refuses to schedule. Multi-user existed only in the console, and in practice a
deployment is one operator running one console against one home. The extra modes enlarged
the security surface — proxy-trust rules, JWT verification, a secret floor, role checks and a
visibility boundary — without a deployment that relied on them.

## Decision

**The console is a single-operator control plane.** One shared bearer token
(`LIMES_CONSOLE_TOKEN`) authenticates every `/api/*` request except the public
`/api/health` probe; `/api/health`, `/` and the built script remain public so a browser can
boot, and authentication still precedes 404. `LIMES_CONSOLE_TOKEN_USER` (default
`operator`) labels the operator.

Removed from the console: `LIMES_CONSOLE_AUTH`; the trusted-header, proxy-secret and JWT
modes (including JWKS/issuer/audience/admin-role settings and the 32-byte JWT secret floor);
SSO/identity-provider integration; owner-based hiding/404; administrator-only endpoints;
and per-user access control. Removed environment variables are ignored; the token is still
required.

Owner fields remain as **single-operator attribution**. Records the console creates carry
`owner = operator`; sessions started by the CLI or another console may be ownerless (null)
and are shown to the token holder like any other. `LIMES_MAX_SESSIONS_PER_OWNER` and
`LIMES_MAX_SPEND_USD_PER_OWNER` remain and apply to the operator. Retention report/prune and
the console audit trail are available to the authenticated token holder, with no administrator
role; the audit `user` is the operator label.

## Consequences

- The authentication surface is one constant-time bearer-token comparison. There is no proxy
  loopback rule, JWT verifier, secret floor, role check or visibility filter to audit.
- Every session under the console's home is visible to whoever holds the token. Owner fields
  are not an isolation boundary; [limitations](../../docs/limitations.md) states this, and a
  deployment that needs separate views must run separate consoles/homes or put its own
  authenticated front door in front of the shared token.
- Existing data stays readable: launch records, console audit rows and the gateway usage
  ledger keep their optional `owner` labels; ownerless records remain valid.
- [ADR 0006](0006-console-control-plane.md) and [ADR 0010](0010-moonbit-console.md) keep their
  historical decisions; their 2026-12-16 update blocks record the removal.
- The black-box contract harness drops the multi-user/JWT cases (39 cases remain) and the docs
  describe only the shared token and the operator label.

## Update (2026-12-20): the console always runs in a container

The single-operator model is unchanged, and it now applies to a console that is always a
container ([ADR 0030](0030-containerized-console-and-socket-launcher.md)). The token is
generated fresh by the host entry (`limes-console start` or `tools/limes-launcher up`), passed
to the console container in its environment (`LIMES_CONSOLE_TOKEN`), printed once and never
written to disk by the console. Because the console container mounts the runtime socket, the
shared bearer token is a root-equivalent credential: anyone holding it can create or remove
containers through the console. Owner fields remain attribution for the one operator; owner
labels on launch records, console audit rows and the gateway ledger do not become access
control, and quotas still apply to the operator. The 2026-12-16 decision above stands.
