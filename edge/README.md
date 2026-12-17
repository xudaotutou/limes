# limes edge — optional external protocol adapters

`limes-edge` is a small MoonBit/ASGI process that lets external clients reach limes without
moving any loop policy out of the kernel. It maps each external request to **one limes
session** through the console's existing operator API:

| external surface | path | becomes |
|---|---|---|
| OpenAI Chat Completions / Responses / Models | `/v1/...` | one limes task per chat request |
| Anthropic Messages | `/v1/messages` | one limes task per message request |
| Agent Client Protocol | `/acp` | one limes task per ACP prompt |
| Agent2Agent | `/a2a`, `/.well-known/agent-card.json` | one limes task per SendMessage |
| Agent Skills validation | `/v1/limes/skills`, `/v1/limes/skills/validate` | read-only index / fault check |

Everything is authenticated by one operator bearer token (`LIMES_EDGE_TOKEN`). That is the
single-operator model, not a multi-tenant identity layer. The edge does not hold a provider
key or an MCP credential; it holds only the console bearer token.

## Run

```sh
just edge
LIMES_EDGE_TOKEN=replace-me \
LIMES_CONSOLE_URL=http://127.0.0.1:18991 \
LIMES_EDGE_LISTEN=127.0.0.1:19080 \
./build/edge/limes-edge
```

## What it deliberately does not do

- no model loop, planner, compactor, scheduler or approval loop;
- no tool selection or automatic skill injection;
- no provider key or MCP credential;
- no hidden conversation history: the external request's text is forwarded as the task and
  the session's final model message is returned;
- no streaming of intermediate limes events beyond what the protocol adapters expose.

The optional edge is allowed to depend on the MoonBit protocol ecosystem (`moonmuse`,
`moonacp`, `moona2a`, `moonskill`). The credential gateway is not: see
[ADR 0015](../docs/adr/0015-lightweight-gateway.md).
