//! UTP v2 protocol command handlers.

use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

use serde_json::{Map, Value, json};

use crate::transport::{call, call_timeout, call_with_receipt, print_error};
use crate::util::{
    caller_identity, caller_slot, current_uid, die, has_control_chars, is_printable_line,
    is_visibility_id, new_uuid_v4, optional_caller_slot, real_path, target_slot,
};

pub fn cmd_diagnose() {
    let resp = call(&json!({ "cmd": "diagnose" }));
    print_error(&resp);
    println!("{}", serde_json::to_string(&resp).unwrap_or_default());
}

pub fn cmd_list() {
    let resp = call(&json!({ "cmd": "list" }));
    print_error(&resp);
    let mut sessions: Vec<&Value> = resp
        .get("sessions")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().collect())
        .unwrap_or_default();
    sessions.sort_by_key(|s| s.get("slot").and_then(|v| v.as_i64()).unwrap_or(0));
    for s in sessions {
        let slot = s.get("slot").and_then(|v| v.as_i64()).unwrap_or(0);
        let title = s.get("title").and_then(|v| v.as_str()).unwrap_or("");
        let harness = s
            .get("harnessId")
            .and_then(|v| v.as_str())
            .filter(|x| !x.is_empty())
            .unwrap_or("shell");
        let profile = s
            .get("launchProfile")
            .and_then(|v| v.as_str())
            .filter(|x| !x.is_empty())
            .unwrap_or("-");
        let id = s.get("id").and_then(|v| v.as_str()).unwrap_or("");
        println!("{}\t{}\t{}\t{}\t{}", slot, title, harness, profile, id);
    }
}

pub fn cmd_inspect(slot: Option<i64>, id: Option<&str>, lines: i64, raw: bool) {
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("inspect"));
    obj.insert("lines".to_string(), json!(lines));
    obj.insert("raw".to_string(), json!(raw));
    if let Some(sid) = id {
        if !sid.is_empty() {
            obj.insert("id".to_string(), json!(sid));
        } else if let Some(sl) = slot {
            obj.insert("slot".to_string(), json!(sl));
        } else {
            die("utp inspect: --slot or --id required");
        }
    } else if let Some(sl) = slot {
        obj.insert("slot".to_string(), json!(sl));
    } else {
        die("utp inspect: --slot or --id required");
    }
    let resp = call(&Value::Object(obj));
    print_error(&resp);
    let text = resp.get("text").and_then(|v| v.as_str()).unwrap_or("");
    println!("{}", text);
}

pub fn cmd_refit(slot: Option<i64>) {
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("refit"));
    if let Some(sl) = slot {
        obj.insert("slot".to_string(), json!(sl));
    }
    let resp = call(&Value::Object(obj));
    print_error(&resp);
    let terminals = resp
        .get("refit")
        .and_then(|r| r.get("terminals"))
        .and_then(|t| t.as_array());
    let Some(list) = terminals else {
        println!("utp refit: no terminals are attached; nothing to refit");
        return;
    };
    if list.is_empty() {
        println!("utp refit: no terminals are attached; nothing to refit");
        return;
    }
    for term in list {
        let sl = term.get("slot").and_then(|v| v.as_i64()).unwrap_or(0);
        let id = term.get("id").and_then(|v| v.as_str()).unwrap_or("");
        println!("refit requested\tslot {}\t{}", sl, id);
    }
    println!("The window applies it on its next frame; use `utp list` or look at the pane to confirm");
}

pub fn cmd_send(
    slot: Option<i64>,
    id: Option<&str>,
    expected_id: Option<&str>,
    text: &str,
    no_enter: bool,
) {
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("send"));
    obj.insert("text".to_string(), json!(text));
    obj.insert("enter".to_string(), json!(!no_enter));
    if let Some(sid) = id {
        if !sid.is_empty() {
            obj.insert("id".to_string(), json!(sid));
        } else if let Some(sl) = slot {
            obj.insert("slot".to_string(), json!(sl));
        } else {
            die("utp send: --slot or --id required");
        }
    } else if let Some(sl) = slot {
        obj.insert("slot".to_string(), json!(sl));
    } else {
        die("utp send: --slot or --id required");
    }
    if let Some(eid) = expected_id {
        if !eid.is_empty() {
            obj.insert("expectedId".to_string(), json!(eid));
        }
    }
    let resp = call(&Value::Object(obj));
    print_error(&resp);
    println!("PTY input queued; write and agent acknowledgment unconfirmed");
}

pub fn cmd_open(harness: Option<&str>, profile: &str, title: Option<&str>, confirm: bool) {
    let h = if let Some(v) = harness.filter(|x| !x.is_empty()) {
        v.to_string()
    } else if let Ok(v) = std::env::var("UTP_HARNESS") {
        if v.is_empty() {
            die("utp open: --harness required (set --harness or UTP_HARNESS; no built-in default)");
        }
        v
    } else {
        die("utp open: --harness required (set --harness or UTP_HARNESS; no built-in default)");
    };
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("open"));
    obj.insert("harnessId".to_string(), json!(h));
    obj.insert("profile".to_string(), json!(profile));
    obj.insert("confirm".to_string(), json!(confirm));
    if let Some(t) = title {
        if !t.is_empty() {
            obj.insert("title".to_string(), json!(t));
        }
    }
    let resp = call(&Value::Object(obj));
    print_error(&resp);
    if !confirm {
        let would = resp.get("would");
        let slot_str = would
            .and_then(|w| w.get("slot"))
            .and_then(|v| v.as_i64())
            .map(|n| n.to_string())
            .unwrap_or_else(|| "None".to_string());
        let mut line = format!(
            "utp open: would start terminal slot {} with UltraTerm Profile '{}'",
            slot_str, profile
        );
        if let Some(wt) = would.and_then(|w| w.get("title")).and_then(|v| v.as_str()) {
            if !wt.is_empty() {
                line.push_str(&format!(" titled '{}'", wt));
            }
        }
        println!("{}", line);
        println!("Dry run only — re-run with --confirm to create the session.");
        return;
    }
    let session = resp.get("session");
    let sl = session
        .and_then(|s| s.get("slot"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    let sid = session
        .and_then(|s| s.get("id"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    println!("opened slot {}\t{}", sl, sid);
}

pub fn cmd_switch_profile(
    profile: &str,
    harness: &str,
    slot_opt: Option<i64>,
    expected_id: Option<&str>,
    confirm: bool,
) {
    let slot = target_slot(slot_opt, "switch-profile");
    if confirm && expected_id.map(|s| s.is_empty()).unwrap_or(true) {
        die("utp switch-profile: --confirm requires --expected-id from a fresh dry run");
    }
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("profile.switch"));
    obj.insert("harnessId".to_string(), json!(harness));
    obj.insert("slot".to_string(), json!(slot));
    obj.insert("profile".to_string(), json!(profile));
    obj.insert("confirm".to_string(), json!(confirm));
    if let Some(eid) = expected_id {
        if !eid.is_empty() {
            obj.insert("expectedId".to_string(), json!(eid));
        }
    }
    let resp = call(&Value::Object(obj));
    print_error(&resp);
    if !confirm {
        let eid = resp
            .get("would")
            .and_then(|w| w.get("id"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty());
        let Some(eid) = eid else {
            die("utp switch-profile: running UltraTerm predates identity-bound confirmation; restart or update the app, then dry-run again");
        };
        println!(
            "utp switch-profile: would replace slot {} ({}) with UltraTerm Profile '{}'",
            slot, eid, profile
        );
        println!(
            "Dry run only — re-run with --confirm --expected-id {} to switch that exact session.",
            eid
        );
        return;
    }
    let session = resp.get("session");
    let sl = session
        .and_then(|s| s.get("slot"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    let sid = session
        .and_then(|s| s.get("id"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    println!("switched slot {} to {}\t{}", sl, profile, sid);
}

pub fn cmd_close(slot: i64, expected_id: Option<&str>, confirm: bool) {
    if confirm && expected_id.map(|s| s.is_empty()).unwrap_or(true) {
        die("utp close: --confirm requires --expected-id from a fresh dry run");
    }
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("close"));
    obj.insert("slot".to_string(), json!(slot));
    obj.insert("confirm".to_string(), json!(confirm));
    if let Some(eid) = expected_id {
        if !eid.is_empty() {
            obj.insert("expectedId".to_string(), json!(eid));
        }
    }
    let resp = call(&Value::Object(obj));
    print_error(&resp);
    if !confirm {
        let would = resp.get("would");
        let wslot = would
            .and_then(|w| w.get("slot"))
            .and_then(|v| v.as_i64())
            .map(|n| n.to_string())
            .unwrap_or_else(|| "None".to_string());
        let eid = would
            .and_then(|w| w.get("id"))
            .and_then(|v| v.as_str())
            .unwrap_or("None");
        println!("utp close: would gracefully close slot {} ({})", wslot, eid);
        println!(
            "Dry run only — re-run with --confirm --expected-id {} to close that exact session.",
            eid
        );
        return;
    }
    let closed = resp.get("closed");
    let cslot = closed
        .and_then(|c| c.get("slot"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    let cid = closed
        .and_then(|c| c.get("id"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    println!("closed slot {}\t{}", cslot, cid);
}

pub fn cmd_register_manager(from_slot: Option<i64>, from_id: &str, to_slot: i64, expected_id: &str) {
    let from = caller_slot(from_slot, "register-manager");
    let resp = call(&json!({
        "cmd": "register.manager",
        "from": from,
        "fromId": from_id,
        "expectedId": expected_id,
        "to": to_slot,
    }));
    print_error(&resp);
    let mgr = resp
        .get("managerSlot")
        .and_then(|v| v.as_i64())
        .unwrap_or(to_slot);
    let wrk = resp.get("from").and_then(|v| v.as_i64()).unwrap_or(from);
    println!("manager slot {} registered for worker slot {}", mgr, wrk);
}

fn until_field(until: &str) -> &'static str {
    match until {
        "read" => "modelRead",
        "acknowledged" => "agentAcknowledged",
        _ => "recorded",
    }
}

pub fn cmd_receipt(receipt_id: &str, wait_secs: Option<i64>, until: &str) {
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("message.receipt"));
    obj.insert("receiptId".to_string(), json!(receipt_id));
    if let Some(w) = wait_secs {
        obj.insert("waitMs".to_string(), json!(w * 1000));
        if until != "recorded" {
            obj.insert("waitUntil".to_string(), json!(until));
        }
    }
    let resp = match wait_secs {
        Some(w) => call_timeout(&Value::Object(obj), (w + 3).max(1) as u64),
        None => call(&Value::Object(obj)),
    };
    print_error(&resp);
    println!("{}", serde_json::to_string(&resp).unwrap_or_default());
    if wait_secs.is_some() {
        if resp.get("waitSupported").and_then(|v| v.as_bool()) != Some(true) {
            die("utp: this server does not support bounded receipt waits; update UltraTerm. No message was resent.");
        }
        if until != "recorded"
            && resp.get("waitUntil").and_then(|v| v.as_str()) != Some(until)
        {
            die(&format!(
                "utp: this server cannot wait for {}; update UltraTerm. No message was resent.",
                until
            ));
        }
        let field = until_field(until);
        if resp.get("waitSatisfied").and_then(|v| v.as_bool()) != Some(true)
            || resp.get(field).and_then(|v| v.as_bool()) != Some(true)
        {
            let state = resp
                .get("deliveryState")
                .and_then(|v| v.as_str())
                .unwrap_or("unknown");
            let guidance = resp.get("guidance").and_then(|v| v.as_str()).unwrap_or("");
            die(&format!(
                "utp: receipt did not reach {} within the wait (now {}). {} No message was resent.",
                until, state, guidance
            ));
        }
    }
}

pub fn cmd_task_done(
    from_id: &str,
    summary: &str,
    from_slot: Option<i64>,
    to_slot: Option<i64>,
    expected_id: Option<&str>,
    receipt_id: Option<&str>,
) {
    if to_slot.is_some() && expected_id.map(|s| s.is_empty()).unwrap_or(true) {
        die("utp task-done: --to requires --expected-id; never guess a replacement manager");
    }
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("task.done"));
    obj.insert("fromId".to_string(), json!(from_id));
    obj.insert("text".to_string(), json!(summary));
    if let Some(f) = from_slot {
        obj.insert("from".to_string(), json!(f));
    }
    if let Some(t) = to_slot {
        obj.insert("to".to_string(), json!(t));
    }
    if let Some(eid) = expected_id {
        if !eid.is_empty() {
            obj.insert("expectedId".to_string(), json!(eid));
        }
    }
    let rid = match receipt_id {
        Some(r) if !r.is_empty() => r.to_string(),
        _ => new_uuid_v4(),
    };
    obj.insert("receiptId".to_string(), json!(rid));
    let resp = call_with_receipt(&Value::Object(obj));
    println!("{}", serde_json::to_string(&resp).unwrap_or_default());
}

pub fn cmd_message(
    from_slot: Option<i64>,
    from_id: Option<&str>,
    to_slot: Option<i64>,
    to_id: Option<&str>,
    text: &str,
    notice_only: bool,
    expected_id: Option<&str>,
    receipt_id: Option<&str>,
) {
    let clean_to_id = to_id.filter(|v| !v.is_empty());
    let clean_expected_id = expected_id.filter(|v| !v.is_empty());
    if clean_to_id.is_none() && to_slot.is_none() {
        die("utp message: --to-id ID (or --to N --expected-id ID) is required");
    }
    if let (Some(tid), Some(eid)) = (clean_to_id, clean_expected_id) {
        if tid != eid {
            die("utp message: --expected-id disagrees with --to-id");
        }
    }
    if !notice_only && clean_to_id.is_none() && clean_expected_id.is_none() {
        die("utp message: --to N requires --expected-id ID, or pass --to-id ID directly (slot numbers shift when terminals close; use `utp list` or the sender id=... from incoming messages)");
    }
    let (from, resolved_from_id) = caller_identity(from_slot, from_id, "message");
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("message"));
    obj.insert("from".to_string(), json!(from));
    if let Some(fid) = resolved_from_id {
        obj.insert("fromId".to_string(), json!(fid));
    }
    if let Some(t) = to_slot {
        obj.insert("to".to_string(), json!(t));
    }
    if let Some(tid) = clean_to_id {
        obj.insert("toId".to_string(), json!(tid));
    }
    obj.insert("text".to_string(), json!(text));
    obj.insert("noticeOnly".to_string(), json!(notice_only));
    if let Some(eid) = clean_expected_id.or_else(|| if to_slot.is_some() { clean_to_id } else { None }) {
        obj.insert("expectedId".to_string(), json!(eid));
    }
    if notice_only {
        let resp = call(&Value::Object(obj));
        print_error(&resp);
        println!("Workspace notice accepted only; not delivered to agent (no acknowledgment)");
    } else {
        let rid = match receipt_id {
            Some(r) if !r.is_empty() => r.to_string(),
            _ => new_uuid_v4(),
        };
        obj.insert("receiptId".to_string(), json!(rid));
        let resp = call_with_receipt(&Value::Object(obj));
        println!("{}", serde_json::to_string(&resp).unwrap_or_default());
    }
}

pub fn cmd_profiles_list(adapter: Option<&str>) {
    let cmd_name = if adapter == Some("omp") {
        "profiles.list"
    } else {
        "profiles.catalog"
    };
    let resp = call(&json!({ "cmd": cmd_name }));
    print_error(&resp);
    if let Some(harnesses) = resp.get("harnesses").and_then(|v| v.as_array()) {
        for h in harnesses {
            let hid = h.get("id").and_then(|v| v.as_str()).unwrap_or("");
            if let Some(profiles) = h.get("profiles").and_then(|v| v.as_array()) {
                for p in profiles {
                    let pid = p.get("id").and_then(|v| v.as_str()).unwrap_or("");
                    let pname = p.get("name").and_then(|v| v.as_str()).unwrap_or("");
                    println!("{}\t{}\t{}", hid, pid, pname);
                }
            }
        }
    }
    if let Some(profiles) = resp.get("profiles").and_then(|v| v.as_array()) {
        for p in profiles {
            let pname = p.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let state = if p.get("active").and_then(|v| v.as_bool()) == Some(true) {
                "active"
            } else {
                "inactive"
            };
            println!("{}\t{}", pname, state);
        }
    }
}

pub fn cmd_profiles_create(
    adapter: Option<&str>,
    name: Option<&str>,
    model: Option<&str>,
    thinking: Option<&str>,
    title_model: Option<&str>,
    routing: Option<&str>,
) {
    if adapter != Some("omp") {
        die("utp profiles create: --adapter omp is required");
    }
    let mut missing: Vec<&str> = Vec::new();
    if name.map(|s| s.is_empty()).unwrap_or(true) {
        missing.push("name");
    }
    if model.map(|s| s.is_empty()).unwrap_or(true) {
        missing.push("model");
    }
    if thinking.map(|s| s.is_empty()).unwrap_or(true) {
        missing.push("thinking");
    }
    if !missing.is_empty() {
        die(&format!("utp profiles create: missing {}", missing.join(", ")));
    }
    let mut obj = Map::new();
    obj.insert("cmd".to_string(), json!("profiles.create"));
    obj.insert("name".to_string(), json!(name.unwrap()));
    obj.insert("model".to_string(), json!(model.unwrap()));
    obj.insert("thinkingLevel".to_string(), json!(thinking.unwrap()));
    if let Some(tm) = title_model {
        if !tm.is_empty() {
            obj.insert("titleModel".to_string(), json!(tm));
        }
    }
    if let Some(rt) = routing {
        let trimmed = rt.trim();
        if !trimmed.is_empty() {
            obj.insert("routing".to_string(), json!(trimmed));
        }
    }
    let resp = call(&Value::Object(obj));
    print_error(&resp);
    if let Some(pname) = resp
        .get("profile")
        .and_then(|p| p.get("name"))
        .and_then(|v| v.as_str())
    {
        println!("{}", pname);
    }
}

pub fn cmd_profiles_remove(adapter: Option<&str>, name: &str) {
    if adapter != Some("omp") {
        die("utp profiles remove: --adapter omp is required");
    }
    let resp = call(&json!({ "cmd": "profiles.remove", "name": name }));
    print_error(&resp);
}

pub fn cmd_profiles_visibility(action: &str, target: Option<&str>, confirm: bool) {
    let command = format!("profiles {}", action);
    if action == "hidden" {
        let resp = call(&json!({ "cmd": "profiles.visibility", "action": "list" }));
        print_error(&resp);
        let Some(entries) = resp.get("hidden").and_then(|v| v.as_array()) else {
            die(&format!("utp {}: malformed profile visibility list reply", command));
        };
        let mut keys: Vec<String> = Vec::new();
        for entry in entries {
            let h = entry.get("harnessId").and_then(|v| v.as_str());
            let p = entry.get("profileId").and_then(|v| v.as_str());
            match (h, p) {
                (Some(hs), Some(ps)) if is_visibility_id(hs) && is_visibility_id(ps) => {
                    let k = format!("{}/{}", hs, ps);
                    if !keys.iter().any(|x| x == &k) {
                        keys.push(k);
                    }
                }
                _ => die(&format!("utp {}: malformed hidden profile in reply", command)),
            }
        }
        keys.sort();
        for k in &keys {
            println!("{}", k);
        }
        if keys.is_empty() {
            eprintln!("no hidden profiles");
        }
        return;
    }

    let raw_target = target.unwrap_or("").trim();
    let Some((harness, profile)) = raw_target.split_once('/') else {
        die(&format!(
            "utp {}: HiddenProfileError: expected HARNESS/PROFILE, each 1-64 lowercase letters, digits, '.', '_' or '-', starting with a letter or digit",
            command
        ));
    };
    if !is_visibility_id(harness) || !is_visibility_id(profile) {
        die(&format!(
            "utp {}: HiddenProfileError: expected HARNESS/PROFILE, each 1-64 lowercase letters, digits, '.', '_' or '-', starting with a letter or digit",
            command
        ));
    }

    let resp = call(&json!({
        "cmd": "profiles.visibility",
        "action": action,
        "harnessId": harness,
        "profile": profile,
        "confirm": confirm,
    }));
    print_error(&resp);
    if resp.get("confirmed").and_then(|v| v.as_bool()) != Some(confirm) {
        die(&format!(
            "utp {}: unexpected reply; run 'utp profiles hidden' to check",
            command
        ));
    }
    let state = if action == "hide" { "hidden" } else { "shown" };
    if !confirm {
        let Some(change) = resp
            .get("would")
            .and_then(|w| w.get("change"))
            .and_then(|v| v.as_bool())
        else {
            die(&format!("utp {}: malformed profile visibility dry-run reply", command));
        };
        if !change {
            println!(
                "utp {}: {}/{} is already {}; dry run, nothing to change",
                command, harness, profile, state
            );
        } else {
            println!(
                "utp {}: would {} {}/{}; dry run, re-run with --confirm to apply",
                command, action, harness, profile
            );
        }
    } else {
        let Some(changed) = resp.get("changed").and_then(|v| v.as_bool()) else {
            die(&format!(
                "utp {}: unexpected reply; run 'utp profiles hidden' to check",
                command
            ));
        };
        if !changed {
            println!("utp {}: {}/{} was already {}", command, harness, profile, state);
        } else {
            println!("utp {}: {} {}/{}", command, state, harness, profile);
        }
    }
}

fn parse_dial_catalog(resp: &Value, command: &str) -> (u64, Vec<Value>) {
    let Some(catalog) = resp.get("catalog").and_then(|v| v.as_object()) else {
        die(&format!("utp {}: malformed dial catalog reply", command));
    };
    let Some(rev) = catalog.get("revision").and_then(|v| v.as_u64()) else {
        die(&format!("utp {}: malformed dial catalog reply", command));
    };
    let Some(dials) = catalog.get("dials").and_then(|v| v.as_array()) else {
        die(&format!("utp {}: malformed dial catalog reply", command));
    };
    let mut seen: Vec<String> = Vec::new();
    for d in dials {
        let Some(obj) = d.as_object() else {
            die(&format!("utp {}: malformed dial in catalog reply", command));
        };
        let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let name = obj.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let kind = obj.get("kind").and_then(|v| v.as_str()).unwrap_or("");
        if !is_printable_line(id, 64)
            || seen.iter().any(|s| s == id)
            || !is_printable_line(name, 100)
            || !obj.get("enabled").and_then(|v| v.as_bool()).is_some()
            || !obj.get("order").and_then(|v| v.as_i64()).is_some()
            || (kind != "builtin" && kind != "http" && kind != "local-counter")
        {
            die(&format!("utp {}: malformed dial in catalog reply", command));
        }
        seen.push(id.to_string());
    }
    (rev, dials.clone())
}

pub fn cmd_dials(action: &str, id_opt: Option<&str>, confirm: bool) {
    let command = format!("dials {}", action);
    let resp = call_timeout(&json!({ "cmd": "provider.dials", "action": "list" }), 50);
    print_error(&resp);
    let (revision, mut dials) = parse_dial_catalog(&resp, &command);
    if action == "list" {
        dials.sort_by(|a, b| {
            let ao = a.get("order").and_then(|v| v.as_i64()).unwrap_or(0);
            let bo = b.get("order").and_then(|v| v.as_i64()).unwrap_or(0);
            let ai = a.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let bi = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
            ao.cmp(&bo).then_with(|| ai.cmp(bi))
        });
        for d in &dials {
            let did = d.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let state = if d.get("enabled").and_then(|v| v.as_bool()) == Some(true) {
                "enabled"
            } else {
                "disabled"
            };
            let kind = d.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let order = d.get("order").and_then(|v| v.as_i64()).unwrap_or(0);
            let name = d.get("name").and_then(|v| v.as_str()).unwrap_or("");
            println!("{}\t{}\t{}\t{}\t{}", did, state, kind, order, name);
        }
        return;
    }

    let wanted = action == "enable";
    let target_id = id_opt.unwrap_or("");
    let Some(dial) = dials
        .iter()
        .find(|d| d.get("id").and_then(|v| v.as_str()) == Some(target_id))
    else {
        die(&format!(
            "utp {}: no dial with that id; see 'utp dials list'",
            command
        ));
    };
    if dial.get("enabled").and_then(|v| v.as_bool()) == Some(wanted) {
        println!("utp {}: dial {} is already {}d", command, target_id, action);
        return;
    }
    if !confirm {
        println!(
            "utp {}: would {} dial {}; dry run, re-run with --confirm to apply",
            command, action, target_id
        );
        return;
    }
    let mut cfg = dial.as_object().cloned().unwrap_or_default();
    cfg.insert("enabled".to_string(), json!(wanted));
    let up = call_timeout(
        &json!({
            "cmd": "provider.dials",
            "action": "upsert",
            "config": Value::Object(cfg),
            "expectedRevision": revision,
        }),
        50,
    );
    if up.get("ok").and_then(|v| v.as_bool()) != Some(true) {
        let err = up.get("error").and_then(|v| v.as_str()).unwrap_or("");
        if err.to_lowercase().contains("revision conflict") {
            die(&format!(
                "utp {}: DialRevisionConflictError: the dial catalog changed after it was read; nothing was changed, rerun 'utp dials {} {} --confirm'",
                command, action, target_id
            ));
        }
    }
    print_error(&up);
    let _ = parse_dial_catalog(&up, &command);
    println!("utp {}: dial {} {}d", command, target_id, action);
}

fn handoff_packet_path(value: &str) -> String {
    let raw = PathBuf::from(value);
    let abs = if raw.is_absolute() {
        raw
    } else {
        std::env::current_dir()
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(raw)
    };
    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(t) = real_path(Path::new("/tmp")) {
        roots.push(t);
    } else {
        roots.push(PathBuf::from("/tmp"));
    }
    let plat_tmp = std::env::temp_dir();
    if let Ok(pt) = real_path(&plat_tmp) {
        if !roots.iter().any(|r| r == &pt) {
            roots.push(pt);
        }
    }
    let resolved_res = real_path(&abs);
    if resolved_res.is_err() {
        die(&format!("utp handoff: packet not found at {}", abs.display()));
    }
    let resolved = resolved_res.unwrap();
    if !roots.iter().any(|r| resolved.starts_with(r)) {
        die("utp handoff: packet must resolve to a file under /tmp");
    }
    let resolved_str = resolved.to_string_lossy().to_string();
    if has_control_chars(&resolved_str) {
        die("utp handoff: packet path must not contain control characters");
    }
    let details_res = std::fs::symlink_metadata(&abs);
    if details_res.is_err() {
        die(&format!("utp handoff: packet not found at {}", abs.display()));
    }
    let details = details_res.unwrap();
    if !details.is_file() || details.file_type().is_symlink() {
        die("utp handoff: packet must be a regular file, not a symlink");
    }
    if details.uid() != current_uid() {
        die("utp handoff: packet must be owned by the current user");
    }
    if (details.mode() & 0o077) != 0 {
        die("utp handoff: packet must be private (chmod 600)");
    }
    let size = details.len();
    if size == 0 || size > 16 * 1024 {
        die("utp handoff: packet must contain 1-16384 bytes");
    }
    resolved_str
}

fn wait_for_terminal_ready(slot: i64) -> Result<(), String> {
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    let mut prev_text: Option<String> = None;
    while std::time::Instant::now() < deadline {
        if crate::util::cancel_requested() {
            return Err("utp handoff: interrupted before packet submission".to_string());
        }
        let rem_secs = deadline
            .saturating_duration_since(std::time::Instant::now())
            .as_secs()
            .clamp(1, crate::transport::TRANSPORT_TIMEOUT_SECS);
        let resp = match crate::transport::call_raw(
            &json!({ "cmd": "inspect", "slot": slot, "lines": 30, "raw": false }),
            rem_secs,
        ) {
            Ok(v) => v,
            Err(f) => return Err(f.message),
        };
        if std::time::Instant::now() >= deadline {
            break;
        }
        if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
            let trimmed = resp
                .get("text")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if !trimmed.is_empty() {
                if prev_text.as_deref() == Some(trimmed.as_str()) {
                    return Ok(());
                }
                prev_text = Some(trimmed);
            } else {
                prev_text = None;
            }
        }
        let sleep_ms = deadline
            .saturating_duration_since(std::time::Instant::now())
            .as_millis()
            .min(500) as u64;
        if sleep_ms > 0 {
            thread::sleep(Duration::from_millis(sleep_ms));
        }
    }
    Err(format!(
        "utp handoff: Terminal {} did not produce stable output within 30 seconds; packet was not submitted",
        slot
    ))
}

fn cleanup_opened_handoff(slot: i64, id: &str) {
    match crate::transport::call_raw(
        &json!({ "cmd": "close", "slot": slot, "expectedId": id, "confirm": true }),
        crate::transport::TRANSPORT_TIMEOUT_SECS,
    ) {
        Err(f) => {
            eprintln!(
                "utp handoff: cleanup for slot {} ({}) did not confirm: {}",
                slot, id, f.message
            );
        }
        Ok(resp) => {
            if resp.get("ok").and_then(|v| v.as_bool()) != Some(true) {
                let err = resp
                    .get("error")
                    .and_then(|v| v.as_str())
                    .unwrap_or("request failed");
                if resp.get("committed").and_then(|v| v.as_bool()) == Some(true) {
                    eprintln!(
                        "utp handoff: cleanup closed slot {} ({}) but reported: {}",
                        slot, id, err
                    );
                } else {
                    eprintln!(
                        "utp handoff: cleanup failed for slot {} ({}): {}",
                        slot, id, err
                    );
                }
            }
        }
    }
}

fn report_uncertain_submission(slot: i64, id: &str) {
    eprintln!(
        "utp handoff: submission to slot {} ({}) did not confirm; the packet may already be delivering, so that session was left untouched — verify with 'utp inspect --slot {}', adopt it, or close it explicitly with --expected-id {}",
        slot, id, slot, id
    );
}

fn submit_handoff(slot: i64, id: &str, packet: &str) -> Result<(), String> {
    let prompt = format!(
        "Read the authoritative handoff packet at {}. Continue every remaining todo without repeating completed work. Reuse its resources and artifacts, preserve its constraints and decisions, and verify before reporting.",
        packet
    );
    let resp = match crate::transport::call_raw(
        &json!({
            "cmd": "send",
            "slot": slot,
            "expectedId": id,
            "text": prompt,
            "enter": true,
        }),
        crate::transport::TRANSPORT_TIMEOUT_SECS,
    ) {
        Ok(v) => v,
        Err(f) => return Err(f.message),
    };
    if resp.get("ok").and_then(|v| v.as_bool()) != Some(true) {
        let err = resp
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or("request failed");
        return Err(format!("utp: {}", err));
    }
    Ok(())
}

pub fn cmd_handoff(
    harness_opt: Option<&str>,
    profile: &str,
    slot_opt: Option<i64>,
    new_slot: bool,
    packet_arg: &str,
    title: Option<&str>,
    manager_slot: i64,
    expected_id: Option<&str>,
    confirm: bool,
    user_authorized: bool,
) {
    let mut harness = match harness_opt {
        Some(h) if !h.is_empty() => h.to_string(),
        _ => std::env::var("UTP_HARNESS").unwrap_or_default(),
    };
    if !new_slot && harness.is_empty() {
        harness = "omp".to_string();
    }
    if harness.is_empty() {
        die("utp handoff: --harness required to open a new slot (set --harness or UTP_HARNESS; no built-in default)");
    }
    if !new_slot && harness != "omp" {
        die("utp handoff: in-place backend supports omp only; use --new-slot for other harnesses");
    }
    let packet = handoff_packet_path(packet_arg);
    if confirm && !user_authorized {
        die("utp handoff: --confirm requires --user-authorized after explicit user permission");
    }
    let caller = optional_caller_slot();
    if !new_slot && Some(manager_slot) == slot_opt {
        die("utp handoff: a worker cannot be its own manager");
    }
    if confirm && !new_slot && caller == slot_opt {
        die("utp handoff: in-place handoff must run from its manager or an external shell so the sender survives the replacement");
    }
    if confirm {
        if let Some(c) = caller {
            if c != manager_slot {
                die("utp handoff: the calling terminal must match --manager-slot");
            }
        }
    }

    let inventory = call(&json!({ "cmd": "list" }));
    print_error(&inventory);
    let sessions = inventory
        .get("sessions")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let find_slot = |sl: i64| -> Option<&Value> {
        sessions
            .iter()
            .find(|s| s.get("slot").and_then(|v| v.as_i64()) == Some(sl))
    };
    let Some(mgr_session) = find_slot(manager_slot) else {
        die(&format!("utp handoff: no live manager on slot {}", manager_slot));
    };
    let mgr_id = mgr_session
        .get("id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    let target_slot: i64;
    if new_slot {
        let mut obj = Map::new();
        obj.insert("cmd".to_string(), json!("open"));
        obj.insert("harnessId".to_string(), json!(harness));
        obj.insert("profile".to_string(), json!(profile));
        obj.insert("confirm".to_string(), json!(confirm));
        if let Some(t) = title {
            if !t.is_empty() {
                obj.insert("title".to_string(), json!(t));
            }
        }
        if confirm {
            crate::util::install_cancel_handlers();
        }
        let resp = call(&Value::Object(obj));
        print_error(&resp);
        if !confirm {
            let wslot = resp
                .get("would")
                .and_then(|w| w.get("slot"))
                .and_then(|v| v.as_i64())
                .map(|n| n.to_string())
                .unwrap_or_else(|| "None".to_string());
            println!(
                "utp handoff: would open worker slot {} with UltraTerm Profile '{}' (harness {}) managed by slot {}",
                wslot, profile, harness, manager_slot
            );
            println!("Dry run only — re-run with --confirm --user-authorized after explicit user permission.");
            return;
        }
        let session = resp.get("session");
        let s_slot = session
            .and_then(|s| s.get("slot"))
            .and_then(|v| v.as_i64())
            .unwrap_or(0);
        let s_id = session
            .and_then(|s| s.get("id"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        if let Err(err) = wait_for_terminal_ready(s_slot) {
            cleanup_opened_handoff(s_slot, &s_id);
            die(&err);
        }
        if crate::util::cancel_requested() {
            cleanup_opened_handoff(s_slot, &s_id);
            die("utp handoff: interrupted before packet submission");
        }
        match crate::transport::call_raw(
            &json!({
                "cmd": "register.manager",
                "from": s_slot,
                "fromId": s_id,
                "to": manager_slot,
                "expectedId": mgr_id,
            }),
            crate::transport::TRANSPORT_TIMEOUT_SECS,
        ) {
            Ok(r) if r.get("ok").and_then(|v| v.as_bool()) == Some(true) => {}
            Ok(r) => {
                let err = r
                    .get("error")
                    .and_then(|v| v.as_str())
                    .unwrap_or("request failed");
                cleanup_opened_handoff(s_slot, &s_id);
                die(&format!("utp: {}", err));
            }
            Err(f) => {
                cleanup_opened_handoff(s_slot, &s_id);
                die(&f.message);
            }
        }
        if crate::util::cancel_requested() {
            cleanup_opened_handoff(s_slot, &s_id);
            die("utp handoff: interrupted before packet submission");
        }
        if let Err(err) = submit_handoff(s_slot, &s_id, &packet) {
            report_uncertain_submission(s_slot, &s_id);
            die(&err);
        }
        target_slot = s_slot;
    } else {
        let slot = slot_opt.unwrap_or(0);
        if confirm && expected_id.map(|s| s.is_empty()).unwrap_or(true) {
            die("utp handoff: in-place --confirm requires --expected-id from a fresh dry run");
        }
        if confirm {
            let eid = expected_id.unwrap();
            let found = find_slot(slot)
                .and_then(|s| s.get("id"))
                .and_then(|v| v.as_str());
            if found != Some(eid) {
                die(&format!(
                    "utp handoff: worker target changed before confirmation; expected {}, found {}; nothing was changed",
                    eid,
                    found.unwrap_or("no session")
                ));
            }
        }
        let mut obj = Map::new();
        obj.insert("cmd".to_string(), json!("profile.switch"));
        obj.insert("harnessId".to_string(), json!(harness));
        obj.insert("slot".to_string(), json!(slot));
        obj.insert("profile".to_string(), json!(profile));
        obj.insert("confirm".to_string(), json!(confirm));
        if let Some(eid) = expected_id {
            if !eid.is_empty() {
                obj.insert("expectedId".to_string(), json!(eid));
            }
        }
        if confirm {
            crate::util::install_cancel_handlers();
        }
        let resp = call(&Value::Object(obj));
        print_error(&resp);
        if !confirm {
            let eid = resp
                .get("would")
                .and_then(|w| w.get("id"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty());
            let Some(eid) = eid else {
                die("utp handoff: running UltraTerm predates identity-bound confirmation; restart or update the app, then dry-run again");
            };
            println!(
                "utp handoff: would replace worker slot {} ({}) with UltraTerm Profile '{}' managed by slot {}",
                slot, eid, profile, manager_slot
            );
            println!(
                "Dry run only — re-run with --confirm --user-authorized --expected-id {} after explicit user permission.",
                eid
            );
            return;
        }
        let session = resp.get("session");
        let s_slot = session
            .and_then(|s| s.get("slot"))
            .and_then(|v| v.as_i64())
            .unwrap_or(0);
        let s_id = session
            .and_then(|s| s.get("id"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if let Err(err) = wait_for_terminal_ready(s_slot) {
            die(&err);
        }
        let reg = call(&json!({
            "cmd": "register.manager",
            "from": s_slot,
            "fromId": s_id,
            "to": manager_slot,
            "expectedId": mgr_id,
        }));
        print_error(&reg);
        if crate::util::cancel_requested() {
            die("utp handoff: interrupted before packet submission");
        }
        if let Err(err) = submit_handoff(s_slot, &s_id, &packet) {
            report_uncertain_submission(s_slot, &s_id);
            die(&err);
        }
        target_slot = s_slot;
    }
    println!("handoff submitted to worker slot {}\t{}", target_slot, packet);
}
