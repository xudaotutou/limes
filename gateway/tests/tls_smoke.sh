#!/bin/sh
# HTTPS upstream smoke test for the credential gateway.
#
# Why this exists: on Linux the gateway's TLS client is the MoonBit runtime's OpenSSL
# loader. At the first https:// request it calls dlopen("libssl.so.3") from the process,
# so the gateway needs an OpenSSL and a libc that match the libc the gateway itself was
# linked against. A statically linked glibc gateway only works when the runtime libc has
# the same version as the build libc; a mismatch crashes inside the loader before any
# error can be caught (exit 136 SIGFPE on AlmaLinux 9 with a Debian 12 build, exit 139
# SIGSEGV in the Alpine image whose libssl is musl-linked). This script checks that path
# end to end, offline: a loopback HTTPS mock provider with a throwaway self-signed cert,
# trusted only by this gateway process through SSL_CERT_FILE.
#
# Run it against the binary built for the target environment:
#   just gateway-tls-test                                        # host artifact; also in just check
#   sh gateway/tests/tls_smoke.sh /path/to/gateway-built-for-alpine
#
# Plain HTTP forwarding is covered by tests/gateway_tests.sh; this is only the TLS leg.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
GATEWAY=${1:-${GATEWAY:-$ROOT/build/gateway/limes-llm-gateway}}

command -v python3 >/dev/null 2>&1 || { echo "python3 needed; skipping"; exit 0; }
command -v openssl >/dev/null 2>&1 || { echo "openssl needed to mint the loopback cert; skipping"; exit 0; }
[ -x "$GATEWAY" ] || { echo "gateway missing or not executable: $GATEWAY (run 'just gateway')" >&2; exit 1; }
# The gateway runs from a temp cwd; resolve its path before changing directory.
GATEWAY=$(CDPATH= cd -- "$(dirname -- "$GATEWAY")" && pwd)/$(basename -- "$GATEWAY")

TMP=$(mktemp -d)
UPSTREAM_PID=""
GATEWAY_PID=""
cleanup() {
  [ -n "$GATEWAY_PID" ] && kill "$GATEWAY_PID" 2>/dev/null || true
  [ -n "$UPSTREAM_PID" ] && kill "$UPSTREAM_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

# Ports come from the OS, like the other gateway suites.
. "$ROOT/tests/ports.sh"
set -- $(alloc_ports 2)
UPSTREAM_PORT=$1
GATEWAY_PORT=$2

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1

wait_port() { # host port
  i=0
  while [ "$i" -lt 200 ]; do
    if python3 - "$1" "$2" <<'PY' 2>/dev/null
import socket, sys
s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=0.2)
s.close()
PY
    then return 0; fi
    i=$((i + 1)); sleep 0.1
  done
  return 1
}

wait_tls_port() { # host port
  i=0
  while [ "$i" -lt 200 ]; do
    if python3 - "$1" "$2" <<'PY' 2>/dev/null
import socket, ssl, sys
ctx = ssl._create_unverified_context()
with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=1) as s:
    with ctx.wrap_socket(s, server_hostname="localhost"):
        pass
PY
    then return 0; fi
    i=$((i + 1)); sleep 0.1
  done
  return 1
}

python3 "$ROOT/gateway/tests/tls_upstream.py" "$UPSTREAM_PORT" "$TMP/cert.pem" "$TMP/key.pem" \
  > "$TMP/up.out" 2> "$TMP/up.err" &
UPSTREAM_PID=$!
if ! wait_tls_port 127.0.0.1 "$UPSTREAM_PORT"; then
  echo "FAIL the loopback HTTPS mock provider did not start" >&2
  cat "$TMP/up.err" >&2 || true
  exit 1
fi

(
  cd "$TMP"
  env LIMES_API_KEY=sk-test-secret \
      LIMES_API_BASE="https://127.0.0.1:$UPSTREAM_PORT/v1" \
      LIMES_GATEWAY_LISTEN="127.0.0.1:$GATEWAY_PORT" \
      LIMES_AUDIT_FILE= \
      SSL_CERT_FILE="$TMP/cert.pem" \
      "$GATEWAY" > "$TMP/gw.out" 2> "$TMP/gw.err"
) &
GATEWAY_PID=$!
if ! wait_port 127.0.0.1 "$GATEWAY_PORT"; then
  echo "FAIL the gateway did not listen on 127.0.0.1:$GATEWAY_PORT" >&2
  cat "$TMP/gw.err" >&2 || true
  exit 1
fi

body='{"model":"tls-smoke","messages":[{"role":"user","content":"hi"}]}'
http=$(curl -sS -m 15 -o "$TMP/response" -w '%{http_code}' \
  -X POST "http://127.0.0.1:$GATEWAY_PORT/v1/chat/completions" \
  -H 'content-type: application/json' -d "$body" 2> "$TMP/curl.err") || http=000

# Give a crashing process a moment to exit, then tell a crash from a bad response.
sleep 0.3
if ! kill -0 "$GATEWAY_PID" 2>/dev/null; then
  rc=0
  wait "$GATEWAY_PID" 2>/dev/null || rc=$?
  bad "the gateway exited while forwarding an HTTPS upstream request (exit $rc)"
  case "$rc" in
    136) echo "     exit 136 = SIGFPE: the statically linked glibc loader called the runtime libc's" >&2
         echo "     __libc_early_init with a mismatched _rtld_global_ro (build/runtime glibc differ)." >&2 ;;
    139) echo "     exit 139 = SIGSEGV: the statically linked glibc loader loaded an incompatible" >&2
         echo "     libc/libssl (for example a musl-linked OpenSSL in an Alpine image)." >&2 ;;
    134) echo "     exit 134 = SIGABRT." >&2 ;;
  esac
  echo "--- gateway stderr:" >&2; cat "$TMP/gw.err" >&2 || true
  echo "--- curl stderr:" >&2; cat "$TMP/curl.err" >&2 || true
  echo "--- runtime libc:" >&2; ldd --version 2>&1 | head -1 >&2 || true
  exit 1
fi

if [ "$http" != "200" ]; then
  bad "HTTPS upstream forwarding returned HTTP $http, expected 200"
  echo "--- gateway stderr:" >&2; cat "$TMP/gw.err" >&2 || true
  echo "--- curl stderr:" >&2; cat "$TMP/curl.err" >&2 || true
  exit 1
fi
ok "an HTTPS upstream request returns 200"

python3 - "$TMP/response" "$body" <<'PY'
import json, sys
resp = json.load(open(sys.argv[1], encoding="utf-8"))
want_body = json.loads(sys.argv[2])
problems = []
if resp.get("choices", [{}])[0].get("message", {}).get("content") != "tls-ok":
    problems.append("upstream response was not passed through")
got = resp.get("received", {})
if got.get("authorization") != "Bearer sk-test-secret":
    problems.append("gateway did not add the Authorization header: %r" % (got.get("authorization"),))
if got.get("body") != want_body:
    problems.append("request body changed: %r" % (got.get("body"),))
if got.get("path") != "/v1/chat/completions":
    problems.append("upstream path changed: %r" % (got.get("path"),))
if problems:
    for p in problems:
        print("FAIL " + p)
    sys.exit(1)
print("ok   the gateway added the key and forwarded the body over TLS")
PY

if [ "$fails" -ne 0 ]; then
  echo "$fails TLS smoke check(s) failed" >&2
  exit 1
fi
echo "TLS smoke: all checks passed ($GATEWAY)"
