//! Reusable MCP client pieces for `limes-mcp` and future host-side tool capabilities.
//!
//! The library never reads a credential. It knows how to read the read-only catalog, build
//! JSON-RPC bodies, and POST them to the per-session credential gateway. Protocol state
//! such as `Mcp-Session-Id` belongs to a future stateful client; the first phase keeps one
//! request per invocation and forwards transport headers from the gateway.

pub mod catalog;
pub mod client;
pub mod config;
pub mod jsonrpc;
