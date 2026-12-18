//! The JSON-RPC envelope and the error shapes around it.
//!
//! Phase 1 uses MCP's Streamable HTTP transport in its plain-JSON form: one POST carries one
//! JSON-RPC request and the gateway returns the upstream response unchanged. Parsing the
//! `text/event-stream` variant is Phase 2; today a server that answers SSE would be printed
//! verbatim, which is honest rather than pretending to understand it.

use serde_json::{json, Value};

/// Errors carried in a response body look like this in both layers:
/// `{"error":{"message":"..."}}` from the gateway, `{"jsonrpc":"2.0","error":{...}}` from
/// an MCP server. The message is the only thing worth printing; a code alone is not.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteError {
    pub message: String,
    pub code: Option<i64>,
}

/// Build the JSON-RPC body for `tools/call`.
///
/// The id is supplied by the caller (one per process invocation) so this function stays
/// pure and reproducible for a test. The arguments must be a JSON object: MCP defines
/// `arguments` as an object, and forwarding a bare array would be a protocol error the
/// upstream would have to reject for us.
pub fn call_body(id: u64, tool: &str, arguments: &Value) -> Result<String, String> {
    call_body_with_key(id, tool, arguments, None)
}

/// Build a `tools/call` body with an optional idempotency key. The key is an MCP extension
/// consumed by the Limes toolhost; other servers may ignore it.
pub fn call_body_with_key(
    id: u64,
    tool: &str,
    arguments: &Value,
    idempotency_key: Option<&str>,
) -> Result<String, String> {
    if !arguments.is_object() {
        return Err(format!(
            "tool arguments must be a JSON object, got {}",
            json_type(arguments)
        ));
    }
    if tool.trim().is_empty() {
        return Err("the tool name is empty".to_string());
    }
    let mut params = json!({
        "name": tool,
        "arguments": arguments,
    });
    if let Some(key) = idempotency_key.filter(|key| !key.trim().is_empty()) {
        params["idempotency_key"] = Value::String(key.to_string());
    }
    let body = json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "tools/call",
        "params": params,
    });
    Ok(body.to_string())
}

/// Build a generic JSON-RPC request. `params` must be an object, because both
/// `initialize` and `tools/list` use object params.
pub fn request_body(id: u64, method: &str, params: Value) -> Result<String, String> {
    if !params.is_object() {
        return Err(format!(
            "JSON-RPC params must be an object, got {}",
            json_type(&params)
        ));
    }
    if method.trim().is_empty() {
        return Err("the JSON-RPC method is empty".to_string());
    }
    Ok(json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": params,
    })
    .to_string())
}

/// Parse an error object out of a response body. Returns `None` when the body is not JSON
/// or carries no error.
pub fn remote_error(body: &str) -> Option<RemoteError> {
    let value: Value = serde_json::from_str(body).ok()?;
    let error = value.get("error")?;
    if error.is_null() {
        return None;
    }
    if let Some(message) = error.get("message").and_then(Value::as_str) {
        return Some(RemoteError {
            message: message.to_string(),
            code: error.get("code").and_then(Value::as_i64),
        });
    }
    // A gateway answers `{"error":{"message":"..."}}`; some servers answer with a bare
    // string. Both are errors; neither is worth dropping.
    if let Some(message) = error.as_str() {
        return Some(RemoteError {
            message: message.to_string(),
            code: None,
        });
    }
    Some(RemoteError {
        message: error.to_string(),
        code: None,
    })
}

/// The `name` of a JSON value's type, for a readable argument error.
pub fn json_type(value: &Value) -> &'static str {
    match value {
        Value::Null => "null",
        Value::Bool(_) => "a boolean",
        Value::Number(_) => "a number",
        Value::String(_) => "a string",
        Value::Array(_) => "an array",
        Value::Object(_) => "an object",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_the_tools_call_envelope() {
        let arguments = json!({"query": "fn main", "limit": 5});
        let body = call_body(7, "search_code", &arguments).unwrap();
        let parsed: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(parsed["jsonrpc"], "2.0");
        assert_eq!(parsed["id"], 7);
        assert_eq!(parsed["method"], "tools/call");
        assert_eq!(parsed["params"]["name"], "search_code");
        assert_eq!(parsed["params"]["arguments"], arguments);
    }

    #[test]
    fn idempotency_key_is_carried_in_params() {
        let arguments = json!({"x": 1});
        let body = call_body_with_key(9, "hello", &arguments, Some("call-9")).unwrap();
        let parsed: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(parsed["params"]["idempotency_key"], "call-9");
        let plain = call_body_with_key(9, "hello", &arguments, None).unwrap();
        let parsed: Value = serde_json::from_str(&plain).unwrap();
        assert!(parsed["params"].get("idempotency_key").is_none());
    }

    #[test]
    fn arguments_must_be_an_object() {
        let error = call_body(1, "search_code", &json!([1, 2, 3])).unwrap_err();
        assert!(error.contains("must be a JSON object"), "{error}");
        let error = call_body(1, "search_code", &json!("a string")).unwrap_err();
        assert!(error.contains("a string"), "{error}");
    }

    #[test]
    fn reads_gateway_and_jsonrpc_errors() {
        let gateway = remote_error(r#"{"error":{"message":"MCP server 'x' is not configured"}}"#);
        assert_eq!(
            gateway,
            Some(RemoteError {
                message: "MCP server 'x' is not configured".into(),
                code: None
            })
        );
        let rpc = remote_error(
            r#"{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"bad params"}}"#,
        );
        assert_eq!(rpc.unwrap().code, Some(-32602));
        assert_eq!(
            remote_error(r#"{"jsonrpc":"2.0","id":1,"result":{}}"#),
            None
        );
        assert_eq!(remote_error("not json at all"), None);
    }

    #[test]
    fn a_bare_string_error_is_still_reported() {
        let error = remote_error(r#"{"error":"upstream said no"}"#).unwrap();
        assert_eq!(error.message, "upstream said no");
    }
}
