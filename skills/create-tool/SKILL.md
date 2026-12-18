---
name: create-tool
description: Build a reusable, verified Wasm tool from a MoonBit .mbtx source and register it through the operator's MCP catalog
---

# Create a tool

Use this skill only when a repeated operation is better as a stable tool than as an
ad-hoc shell command. The model decides what to build, how to test it, and whether to
ask an operator to publish it. The runtime does not generate or publish tools on its own.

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

## 3. Test and build

```sh
limes-forge test my-tool
limes-forge build my-tool
limes-forge inspect my-tool
```

`limes-forge` is a builder, not a publisher. It invokes the MoonBit build tool, writes
`dist/tool.wasm` and `dist/tool.manifest.json`, and computes source/Wasm digests. It must
not see provider or MCP credentials.

## 4. Ask for registration

A built artifact is session-local until an operator registers it. Give the operator:

- the tool name and version;
- `dist/tool.manifest.json`;
- the `wasmSha256` and source digest;
- the requested permissions;
- the toolhost URL, if a toolhost process is already serving it.

The v1 registration reuses the operator MCP registry: one artifact is served by a
`limes-toolhost serve` process and registered as one MCP server. A process may serve
several artifacts, but start with one and keep tool names unique. The existing per-session
`sessions` map is the tool allowlist.

Example operator config (not something the model edits itself):

```json
{
  "servers": [
    {
      "name": "word_count",
      "url": "http://127.0.0.1:19876/mcp",
      "auth_header": "",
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
      ]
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
`limes-mcp`; arbitrary commands require an explicit `allow_shell` grant at launch.

Do not:

- publish the artifact yourself;
- add it to another session's allowlist;
- grant permissions the tool did not request;
- edit the operator's registry;
- turn the build loop into an automatic publish loop.
