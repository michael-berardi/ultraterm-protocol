//! JSON Lines control-socket transport for UTP v2.

use std::io::{ErrorKind, Read, Write};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::util::{MAX_REPLY_BYTES, MAX_REQUEST_BYTES, die, socket_path};

pub const TRANSPORT_TIMEOUT_SECS: u64 = 10;

pub struct TransportFailure {
    pub message: String,
    pub sent: bool,
}

fn is_readonly_request(req: &Value) -> bool {
    let cmd = req.get("cmd").and_then(|v| v.as_str()).unwrap_or("");
    match cmd {
        "list" | "inspect" | "diagnose" | "profiles.list" | "profiles.catalog"
        | "message.receipt" => true,
        "open" | "close" | "profile.switch" | "profiles.visibility" => {
            req.get("action").and_then(|v| v.as_str()) == Some("list")
                || !req.get("confirm").and_then(|v| v.as_bool()).unwrap_or(false)
        }
        "provider.dials" => req.get("action").and_then(|v| v.as_str()) == Some("list"),
        _ => false,
    }
}

fn fail_transport(reason: &str, sent: bool, readonly: bool) -> TransportFailure {
    let outcome = if sent && !readonly {
        "; mutation outcome unknown; do not retry automatically; reconcile with read-only queries"
    } else if !sent {
        "; no request sent"
    } else {
        "; read-only request failed"
    };
    TransportFailure {
        message: format!("utp: {}{}", reason, outcome),
        sent,
    }
}

pub fn call_raw(request: &Value, timeout_secs: u64) -> Result<Value, TransportFailure> {
    let readonly = is_readonly_request(request);
    let mut payload = serde_json::to_string(request)
        .map_err(|_| fail_transport("failed to serialize request", false, readonly))?;
    payload.push('\n');
    let payload_bytes = payload.as_bytes();
    if payload_bytes.len() > MAX_REQUEST_BYTES {
        return Err(fail_transport("request exceeds 65536-byte limit", false, readonly));
    }

    let path = socket_path();
    // Standard sockaddr_un.sun_path length check before connect.
    if path.as_bytes().len() >= 104 {
        if let Err(e) = UnixStream::connect(&path) {
            let msg = e.to_string().to_lowercase();
            if e.kind() == ErrorKind::NotFound {
                return Err(fail_transport(
                    "control socket not found (is UltraTerm running?)",
                    false,
                    readonly,
                ));
            }
            if msg.contains("too long") || msg.contains("nametoolong") {
                return Err(fail_transport(
                    &format!(
                        "SocketPathTooLongError: control socket path is too long ({} bytes)",
                        path.as_bytes().len()
                    ),
                    false,
                    readonly,
                ));
            }
            return Err(fail_transport(
                &format!("SocketPathTooLongError: control socket path is too long ({} bytes)", path.as_bytes().len()),
                false,
                readonly,
            ));
        }
    }

    let start = Instant::now();
    let deadline = Duration::from_secs(timeout_secs);

    let mut sock = match UnixStream::connect(&path) {
        Ok(s) => s,
        Err(e) => {
            let msg = e.to_string().to_lowercase();
            if e.kind() == ErrorKind::NotFound {
                return Err(fail_transport(
                    "control socket not found (is UltraTerm running?)",
                    false,
                    readonly,
                ));
            }
            if e.kind() == ErrorKind::ConnectionRefused {
                return Err(fail_transport("control socket connection refused", false, readonly));
            }
            if msg.contains("too long") || msg.contains("nametoolong") {
                return Err(fail_transport(
                    &format!(
                        "SocketPathTooLongError: control socket path is too long ({} bytes)",
                        path.as_bytes().len()
                    ),
                    false,
                    readonly,
                ));
            }
            return Err(fail_transport(
                "control socket disconnected or unavailable",
                false,
                readonly,
            ));
        }
    };

    let elapsed = start.elapsed();
    if elapsed >= deadline {
        return Err(fail_transport("transport timeout", false, readonly));
    }
    let rem = deadline - elapsed;
    let _ = sock.set_read_timeout(Some(rem));
    let _ = sock.set_write_timeout(Some(rem));

    // Once write_all begins, bytes may have reached the app; never replay.
    let sent = true;
    if let Err(e) = sock.write_all(payload_bytes) {
        if e.kind() == ErrorKind::TimedOut || e.kind() == ErrorKind::WouldBlock {
            return Err(fail_transport("transport timeout", sent, readonly));
        }
        return Err(fail_transport(
            "control socket disconnected or unavailable",
            sent,
            readonly,
        ));
    }
    let _ = sock.flush();

    let mut data: Vec<u8> = Vec::new();
    let mut buf = vec![0u8; 65536];
    let line_bytes: Vec<u8>;
    loop {
        let elapsed = start.elapsed();
        if elapsed >= deadline {
            return Err(fail_transport("transport timeout", sent, readonly));
        }
        let rem = deadline - elapsed;
        let _ = sock.set_read_timeout(Some(rem));

        let remaining_cap = (MAX_REPLY_BYTES + 1).saturating_sub(data.len());
        let to_read = if remaining_cap < buf.len() {
            remaining_cap
        } else {
            buf.len()
        };
        if to_read == 0 {
            return Err(fail_transport("oversized reply", sent, readonly));
        }
        match sock.read(&mut buf[..to_read]) {
            Ok(0) => {
                if data.is_empty() {
                    return Err(fail_transport("disconnected before reply", sent, readonly));
                } else {
                    return Err(fail_transport("truncated reply", sent, readonly));
                }
            }
            Ok(n) => {
                data.extend_from_slice(&buf[..n]);
                if let Some(pos) = data.iter().position(|b| *b == b'\n') {
                    if pos > MAX_REPLY_BYTES {
                        return Err(fail_transport("oversized reply", sent, readonly));
                    }
                    line_bytes = data[..pos].to_vec();
                    break;
                }
                if data.len() > MAX_REPLY_BYTES {
                    return Err(fail_transport("oversized reply", sent, readonly));
                }
            }
            Err(e) => {
                if e.kind() == ErrorKind::Interrupted {
                    continue;
                }
                if e.kind() == ErrorKind::TimedOut || e.kind() == ErrorKind::WouldBlock {
                    return Err(fail_transport("transport timeout", sent, readonly));
                }
                return Err(fail_transport(
                    "control socket disconnected or unavailable",
                    sent,
                    readonly,
                ));
            }
        }
    }

    let text = std::str::from_utf8(&line_bytes)
        .map_err(|_| fail_transport("malformed JSON reply", sent, readonly))?;
    let response: Value = serde_json::from_str(text)
        .map_err(|_| fail_transport("malformed JSON reply", sent, readonly))?;
    let obj = match response.as_object() {
        Some(o) => o,
        None => {
            return Err(fail_transport(
                "malformed reply: expected object with boolean ok",
                sent,
                readonly,
            ));
        }
    };
    let ok_val = match obj.get("ok").and_then(|v| v.as_bool()) {
        Some(b) => b,
        None => {
            return Err(fail_transport(
                "malformed reply: expected object with boolean ok",
                sent,
                readonly,
            ));
        }
    };
    if ok_val && request.get("cmd").and_then(|v| v.as_str()) == Some("inspect") {
        if !obj.get("text").and_then(|v| v.as_str()).is_some() {
            return Err(fail_transport(
                "malformed inspect reply: expected text string",
                sent,
                readonly,
            ));
        }
    }
    Ok(response)
}

pub fn call(request: &Value) -> Value {
    let res = call_raw(request, TRANSPORT_TIMEOUT_SECS);
    match res {
        Ok(v) => return v,
        Err(f) => {
            eprintln!("{}", f.message);
            std::process::exit(1);
        }
    }
}

pub fn call_timeout(request: &Value, timeout_secs: u64) -> Value {
    let res = call_raw(request, timeout_secs);
    match res {
        Ok(v) => return v,
        Err(f) => {
            eprintln!("{}", f.message);
            std::process::exit(1);
        }
    }
}

pub fn print_error(response: &Value) {
    if response.get("ok").and_then(|v| v.as_bool()) != Some(true) {
        let err = response
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or("request failed");
        let mut msg = format!("utp: {}", err);
        if response.get("committed").and_then(|v| v.as_bool()) == Some(true) {
            msg.push_str(
                "; the change was committed, so do not retry it; reconcile with 'utp list'",
            );
        }
        die(&msg);
    }
}

pub fn call_with_receipt(request: &Value) -> Value {
    let receipt_id = request
        .get("receiptId")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let res = call_raw(request, TRANSPORT_TIMEOUT_SECS);
    let response = match res {
        Ok(v) => v,
        Err(f) => {
            if f.sent {
                eprintln!(
                    "receiptId={} (outcome unknown: the server may or may not have recorded it; query receipt before considering retry and reuse this id; 'unknown receipt' means it never did)",
                    receipt_id
                );
            }
            eprintln!("{}", f.message);
            std::process::exit(1);
        }
    };
    if response.get("ok").and_then(|v| v.as_bool()) == Some(true) {
        eprintln!("receiptId={} (query receipt before considering retry)", receipt_id);
        return response;
    }
    let mut error = response
        .get("error")
        .and_then(|v| v.as_str())
        .unwrap_or("request failed")
        .to_string();
    let known = response.get("receiptKnown").and_then(|v| v.as_bool());
    if known == Some(true) || (known.is_none() && error.contains("retry same receipt ID")) {
        eprintln!(
            "receiptId={} (refused, but the server holds this receipt; query it before considering retry)",
            receipt_id
        );
    } else if known == Some(false) {
        error.push_str(&format!(
            " [refused: nothing was queued and no receipt {} exists]",
            receipt_id
        ));
    }
    die(&format!("utp: {}", error));
}
