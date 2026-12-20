---
name: create-tool
description: Build a reusable, verified Wasm tool from a MoonBit .mbtx source and register it through the operator's MCP catalog
---

# Create a tool

Use this skill only when a repeated operation is better as a stable tool than as an
ad-hoc shell command. The model decides what to build, how to test it, and whether to
ask an operator to publish it. The runtime does not generate or publish tools on its own.

The builder is the `limes:code-moonbit` image (`limes-forge` + `limes-toolhost` + the MoonBit
toolchain); the default `limes:dev` image has neither. The closed loop is
[ADR 0029](../../docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) and
[docs/mcp.md](../../docs/mcp.md#the-tool-loop-closed).

## 1. Define the contract

Create a tool directory with:

```text
my-tool/
  tool.json
  src/main.mbtx
```

`tool.json`:

```json
{
  "name": "word_count",
  "version": "0.1.0",
  "description": "Count words in a UTF-8 text",
  "entry": "src/main.mbtx",
  "inputSchema": {
    "type": "object",
    "properties": {"text": {"type": "string"}},
    "required": ["text"]
  },
  "permissions": {
    "fs": {"read": [], "write": []},
    "net": {"dns": [], "connect": [], "bind": []},
    "env": {"from_host": [], "required_from_host": [], "set": {}},
    "process": {"spawn": false}
  }
}
```

Start with empty permissions. Add a permission only when the tool genuinely needs it.

## 2. Write the tool

The first ABI is JSON in / JSON out:

```moonbit
fn main {
  println("{\"result\":\"hello\"}")
}
```

Read `tool.json` for the input schema. A non-zero exit is a failed tool call. Keep
diagnostics on stderr and the result on stdout.

## 3. Test and build (builder image + forge grant)

Run inside a **`limes:code-moonbit`** session that was launched with `forge` (and `shell`)
granted — the console's `allow_forge` / `allow_shell` flags, or `LIMES_ALLOW_FORGE=1` /
`LIMES_ALLOW_SHELL=1` in a bare CLI run:

```sh
limes-forge build my-tool
limes-forge test my-tool
limes-forge inspect my-tool
```

- `limes-forge` is a builder, not a publisher. It invokes the MoonBit build tool, writes
  `dist/tool.wasm` and `dist/tool.manifest.json`, and computes source/Wasm digests. It must
  not see provider or MCP credentials.
- `limes-forge build` writes the manifest with `sourceSha256` and `wasmSha256`;
  `limes-forge test` runs the artifact through `limes-toolhost run` and prints
  `tool artifact test passed` on success.
- With `allow_forge` off, the host refuses a direct `limes-forge` command and says the
  builder capability is off for this session. That is a best-effort grant check, not a
  security boundary — the builder image is the real gate. If this session was not launched
  with the grant or the builder image, ask the operator; do not try to work around it.
- A tool-first session (`allow_shell: false`) has no general shell: only the constrained
  `limes-mcp` bridge is allowed. Building needs the shell+forge session.

## 4. Ask for registration

A built artifact is session-local until an operator serves and registers it. Give the
operator:

- the tool name and version;
- the path to `dist/tool.manifest.json`;
- the `wasmSha256` and `sourceSha256` digests;
- the requested permissions;
- which sessions should be allowed to use it (`visibility: shared` means every session;
  `visibility: session` requires listing them).

The operator does the following (you do not):

1. **Serve** the artifact with `limes-toolhost` — a host process bound to
   `127.0.0.1:<port>`, or the `limes-toolhost:dev` image on a private Compose/session network
   bound to `0.0.0.0:<port>` inside that network and reachable only from the gateway:

   ```sh
   limes-toolhost serve my-tool/dist/tool.manifest.json --listen 127.0.0.1:19876
   ```

2. **Register** it once with the helper; it validates the manifest and entry digest, writes
   the console registry entry and merges the per-session allowlist, and is safe to re-run:

   ```sh
   limes-toolhost register my-tool/dist/tool.manifest.json \
     --registry <operator-registry.json> \
     --url http://<gateway-reachable-toolhost>:19876/mcp \
     --server word_count \
     --session session-b \
     --visibility session
   ```

   `--url` is the URL **as the gateway sees it**; `--server` names the registry entry;
   `--session` may be repeated; `--print` shows the resulting server entry without writing.
   A tampered or missing Wasm entry is refused, never registered. One artifact per server
   entry; a name collision with a different artifact is an error.

3. **Console hot add**: the console re-reads `LIMES_MCP_CONFIG_FILE` on the next
   MCP-touching request, validates it, updates `GET /api/tools` and rewrites
   `<home>/mcp/catalog.json`. No console restart is needed when a tool is added; a malformed
   edit keeps the last good state.

The v1 registration reuses the operator MCP registry: one artifact is served by a
`limes-toolhost serve` process and registered as one MCP server. A process may serve several
artifacts, but start with one and keep tool names unique. The existing per-session `sessions` map is the tool allowlist. The console remains the
registry's validator and catalog generator; it never starts or stops the toolhost.

For a local-first console, the operator also sets the MCP environment and a container-reachable
listen address (the full recipe is in
[docs/local-first.md](../../docs/local-first.md#tools-wasm-tool-artifacts)):

```sh
export LIMES_MCP_CONFIG_FILE=<registry-outside-LIMES_HOME>
export LIMES_MCP_SECRETS_DIR=<empty-or-secrets-dir-outside-LIMES_HOME>
export LIMES_MCP_INTERNAL_TOKEN=<console-gateway-service-token>
export LIMES_LAUNCHER_MCP_INTERNAL_URL=http://<container-reachable-console>:18991
```

The launcher then gives the gateway the console lease and the agent the generated catalog
(`LIMES_MCP_CATALOG=/state/mcp/catalog.json`) and session token; the toolhost URL registered
above must be reachable from that gateway. If `limes-mcp list` does not show the tool, check
that the toolhost is running and the registry URL matches what the gateway can reach.

Example registry entry the helper writes (the console validates this same shape; the full
format is in [docs/mcp.md](../../docs/mcp.md#artifact-metadata-and-get-apitools)):

```json
{
  "servers": [
    {
      "name": "word_count",
      "url": "http://127.0.0.1:19876/mcp",
      "auth_header": "",
      "credential": "word_count",
      "tools": [
        {
          "name": "word_count",
          "description": "Count words in a UTF-8 text",
          "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"]
          }
        }
      ],
      "artifact": {
        "name": "word_count",
        "version": "0.1.0",
        "description": "Count words in a UTF-8 text",
        "runtime": "moonrun-v1",
        "inputSchema": {
          "type": "object",
          "properties": {"text": {"type": "string"}},
          "required": ["text"]
        },
        "permissions": {"fs": {"read": [], "write": []}},
        "sourceSha256": "<64 lowercase hex>",
        "wasmSha256": "<64 lowercase hex>",
        "visibility": "shared"
      }
    }
  ],
  "sessions": {"session-a": ["word_count"]}
}
```

## 5. Use it

Once allowed, call it the same way as any other MCP tool:

```sh
limes-mcp list
limes-mcp describe word_count word_count
limes-mcp call word_count word_count '{"text":"one two three"}'
```

With the tool-first capability profile, arbitrary shell is off. The host permits only
`limes-mcp`; arbitrary commands require an explicit `allow_shell` grant at launch. There is
no typed `tools` import: the bridge is the chosen call path, so each call is one shell + CLI
round trip and needs the gateway reachable from the session
([ADR 0029](../../docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).

Do not:

- publish the artifact yourself;
- run `limes-toolhost register` or edit the operator's registry;
- start or reconfigure a toolhost, or add the tool to another session's allowlist;
- grant permissions the tool did not request;
- turn the build loop into an automatic publish loop.
