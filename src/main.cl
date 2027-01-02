mod args;
mod commands;
mod hooks;
mod transport;
mod update;
mod util;

use args::{reject_inline, split_flag_value, take_i64, take_value};
use util::{CLIENT_VERSION, die, die_code, is_uuid_like, is_valid_i64};

fn print_help() {
    println!(
        "utp — UltraTerm Protocol CLI ({})

Control socket for UltraTerm terminals and UltraTerm Profiles.
Speaks JSON Lines to ~/.ultraterm/utp.sock.

Usage:
  utp list                              # read-only attached-terminal inventory
  utp inspect --slot 2 [--lines 80] [--raw] [--no-uc]
                                        # read-only PTY history; --no-uc is a deprecated no-op
  utp send --slot 2 \"ls -la\"            # target PTY input + Enter
  utp refit [--slot N]                  # refit and redraw one terminal, or all; output only
  utp message --to-id ID \"tests are green\"   (or --to N --expected-id ID)
                                        # native durable inbox; unsupported hosts fail, no PTY input
  utp receipt ID [--wait S] [--until recorded|read|acknowledged]
  utp open --harness HARNESS --profile NAME [--title s] [--confirm]
                                        # lowest free slot; dry-run by default
  utp close --slot N [--expected-id ID] [--confirm]
                                        # target slot only; dry-run binds ID
  utp switch-profile PROFILE [--harness omp] [--slot N] [--expected-id ID] [--confirm]
                                        # target replacement; dry-run binds ID
  utp handoff [--harness HARNESS] --profile NAME (--slot N | --new-slot) --packet /tmp/PACKET --manager-slot M
                                        # dry-run; confirmation requires user permission
  utp report --route ROUTE --project NAME [--new ITEM] [--changed ITEM] [--fixed ITEM]
  utp redact --route ROUTE --project NAME --message-id N [--message-id N ...] --reason TEXT
  utp register-manager --from N --from-id ID --slot N --expected-id ID
  utp task-done --from-id ID --summary TEXT [--from N] [--to N --expected-id ID]
  utp profiles list|create|remove|hidden|hide|show
  utp dials list|enable|disable ID [--confirm]
  utp diagnose                          # read-only aggregate control socket health (JSON)
  utp update [--check|--skip|--auto on|off|status|--checks on|off|status|--rollback]
  utp version                           # print bare version string

Options:
  -h, --help      show this help message and exit
  --version       show program's version number and exit",
        CLIENT_VERSION
    );
}

fn dispatch(args: &[String]) {
    if args.is_empty() {
        print_help();
        die_code("", 2);
    }
    let first = args[0].as_str();
    if first == "-h" || first == "--help" {
        print_help();
        return;
    }
    if first == "--version" {
        println!("utp {}", CLIENT_VERSION);
        return;
    }
    if first == "version" {
        println!("{}", CLIENT_VERSION);
        return;
    }

    let rest = &args[1..];
    match first {
        "diagnose" => {
            if rest.iter().any(|a| a == "-h" || a == "--help") {
                println!("usage: utp diagnose");
                return;
            }
            if !rest.is_empty() {
                die(&format!("utp diagnose: unexpected argument: {}", rest[0]));
            }
            commands::cmd_diagnose();
        }
        "list" => {
            if rest.iter().any(|a| a == "-h" || a == "--help") {
                println!("usage: utp list");
                return;
            }
            if !rest.is_empty() {
                die(&format!("utp list: unexpected argument: {}", rest[0]));
            }
            commands::cmd_list();
        }
        "savings" => {
            die("utp: UltraCompact savings were removed");
        }
        "inspect" => {
            let mut slot: Option<i64> = None;
            let mut id: Option<String> = None;
            let mut lines: i64 = 80;
            let mut raw = false;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp inspect [--slot N | --id ID] [--lines N] [--raw] [--no-uc]");
                        return;
                    }
                    "--slot" => slot = Some(take_i64(rest, &mut i, inline, "--slot")),
                    "--id" => id = Some(take_value(rest, &mut i, inline, "--id")),
                    "--lines" => lines = take_i64(rest, &mut i, inline, "--lines"),
                    "--raw" => { reject_inline(inline, "--raw"); raw = true; }
                    "--no-uc" => { reject_inline(inline, "--no-uc"); } // deprecated no-op
                    other => die(&format!("utp inspect: unknown argument: {}", other)),
                }
                i += 1;
            }
            commands::cmd_inspect(slot, id.as_deref(), lines, raw);
        }
        "refit" => {
            let mut slot: Option<i64> = None;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp refit [--slot N]");
                        return;
                    }
                    "--slot" => slot = Some(take_i64(rest, &mut i, inline, "--slot")),
                    other => die(&format!("utp refit: unknown argument: {}", other)),
                }
                i += 1;
            }
            commands::cmd_refit(slot);
        }
        "send" => {
            let mut slot: Option<i64> = None;
            let mut id: Option<String> = None;
            let mut expected_id: Option<String> = None;
            let mut no_enter = false;
            let mut text: Option<String> = None;
            let mut after_sep = false;
            let mut i = 0;
            while i < rest.len() {
                if !after_sep && rest[i] == "--" {
                    after_sep = true;
                    i += 1;
                    continue;
                }
                if !after_sep {
                    let (flag, inline) = split_flag_value(&rest[i]);
                    match flag {
                        "-h" | "--help" => {
                            println!("usage: utp send [--slot N | --id ID] [--expected-id ID] [--no-enter] TEXT");
                            return;
                        }
                        "--slot" => slot = Some(take_i64(rest, &mut i, inline, "--slot")),
                        "--id" => id = Some(take_value(rest, &mut i, inline, "--id")),
                        "--expected-id" => expected_id = Some(take_value(rest, &mut i, inline, "--expected-id")),
                        "--no-enter" => { reject_inline(inline, "--no-enter"); no_enter = true; }
                        other if other.starts_with('-') => die(&format!("utp send: unknown option: {}", other)),
                        _ => {
                            if text.is_none() {
                                text = Some(rest[i].clone());
                            } else {
                                die(&format!("utp send: unexpected argument: {}", rest[i]));
                            }
                        }
                    }
                } else if text.is_none() {
                    text = Some(rest[i].clone());
                } else {
                    die(&format!("utp send: unexpected argument: {}", rest[i]));
                }
                i += 1;
            }
            let Some(msg) = text else {
                die("utp send: text argument required");
            };
            commands::cmd_send(slot, id.as_deref(), expected_id.as_deref(), &msg, no_enter);
        }
        "open" => {
            let mut harness: Option<String> = None;
            let mut profile: Option<String> = None;
            let mut title: Option<String> = None;
            let mut confirm = false;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp open --harness HARNESS --profile PROFILE [--title TITLE] [--confirm]");
                        return;
                    }
                    "--harness" => harness = Some(take_value(rest, &mut i, inline, "--harness")),
                    "--profile" => profile = Some(take_value(rest, &mut i, inline, "--profile")),
                    "--title" => title = Some(take_value(rest, &mut i, inline, "--title")),
                    "--confirm" => { reject_inline(inline, "--confirm"); confirm = true; }
                    other => die(&format!("utp open: unknown argument: {}", other)),
                }
                i += 1;
            }
            let Some(p) = profile else {
                die("utp open: --profile is required");
            };
            commands::cmd_open(harness.as_deref(), &p, title.as_deref(), confirm);
        }
        "switch-profile" => {
            let mut profile: Option<String> = None;
            let mut harness = "omp".to_string();
            let mut slot: Option<i64> = None;
            let mut expected_id: Option<String> = None;
            let mut confirm = false;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp switch-profile PROFILE [--harness omp] [--slot N] [--expected-id ID] [--confirm]");
                        return;
                    }
                    "--harness" => harness = take_value(rest, &mut i, inline, "--harness"),
                    "--slot" => slot = Some(take_i64(rest, &mut i, inline, "--slot")),
                    "--expected-id" => expected_id = Some(take_value(rest, &mut i, inline, "--expected-id")),
                    "--confirm" => { reject_inline(inline, "--confirm"); confirm = true; }
                    other if other.starts_with('-') => die(&format!("utp switch-profile: unknown option: {}", other)),
                    _ => {
                        if profile.is_none() {
                            profile = Some(rest[i].clone());
                        } else {
                            die(&format!("utp switch-profile: unexpected argument: {}", rest[i]));
                        }
                    }
                }
                i += 1;
            }
            if harness != "omp" {
                die("utp switch-profile: --harness supports omp only");
            }
            let Some(p) = profile else {
                die("utp switch-profile: profile argument required");
            };
            commands::cmd_switch_profile(&p, &harness, slot, expected_id.as_deref(), confirm);
        }
        "handoff" => {
            let mut harness: Option<String> = None;
            let mut profile: Option<String> = None;
            let mut slot: Option<i64> = None;
            let mut new_slot = false;
            let mut packet: Option<String> = None;
            let mut title: Option<String> = None;
            let mut manager_slot: Option<i64> = None;
            let mut expected_id: Option<String> = None;
            let mut confirm = false;
            let mut user_authorized = false;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp handoff [--harness H] --profile NAME (--slot N | --new-slot) --packet /tmp/PACKET --manager-slot M [--title T] [--expected-id ID] [--confirm] [--user-authorized]");
                        return;
                    }
                    "--harness" => harness = Some(take_value(rest, &mut i, inline, "--harness")),
                    "--profile" => profile = Some(take_value(rest, &mut i, inline, "--profile")),
                    "--slot" => slot = Some(take_i64(rest, &mut i, inline, "--slot")),
                    "--new-slot" => { reject_inline(inline, "--new-slot"); new_slot = true; }
                    "--packet" => packet = Some(take_value(rest, &mut i, inline, "--packet")),
                    "--title" => title = Some(take_value(rest, &mut i, inline, "--title")),
                    "--manager-slot" => manager_slot = Some(take_i64(rest, &mut i, inline, "--manager-slot")),
                    "--expected-id" => expected_id = Some(take_value(rest, &mut i, inline, "--expected-id")),
                    "--confirm" => { reject_inline(inline, "--confirm"); confirm = true; }
                    "--user-authorized" => { reject_inline(inline, "--user-authorized"); user_authorized = true; }
                    other => die(&format!("utp handoff: unknown argument: {}", other)),
                }
                i += 1;
            }
            if slot.is_some() && new_slot {
                die("utp handoff: --slot and --new-slot are mutually exclusive");
            }
            if slot.is_none() && !new_slot {
                die("utp handoff: one of --slot or --new-slot is required");
            }
            let Some(p) = profile else { die("utp handoff: --profile is required"); };
            let Some(pkt) = packet else { die("utp handoff: --packet is required"); };
            let Some(mgr) = manager_slot else { die("utp handoff: --manager-slot is required"); };
            commands::cmd_handoff(
                harness.as_deref(),
                &p,
                slot,
                new_slot,
                &pkt,
                title.as_deref(),
                mgr,
                expected_id.as_deref(),
                confirm,
                user_authorized,
            );
        }
        "close" => {
            let mut slot: Option<i64> = None;
            let mut expected_id: Option<String> = None;
            let mut confirm = false;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp close --slot N [--expected-id ID] [--confirm]");
                        return;
                    }
                    "--slot" => slot = Some(take_i64(rest, &mut i, inline, "--slot")),
                    "--expected-id" => expected_id = Some(take_value(rest, &mut i, inline, "--expected-id")),
                    "--confirm" => { reject_inline(inline, "--confirm"); confirm = true; }
                    other => die(&format!("utp close: unknown argument: {}", other)),
                }
                i += 1;
            }
            let Some(sl) = slot else { die("utp close: --slot is required"); };
            commands::cmd_close(sl, expected_id.as_deref(), confirm);
        }
        "message" => {
            let mut from_slot: Option<i64> = None;
            let mut from_id: Option<String> = None;
            let mut to_slot: Option<i64> = None;
            let mut to_id: Option<String> = None;
            let mut notice_only = false;
            let mut receipt_id: Option<String> = None;
            let mut expected_id: Option<String> = None;
            let mut text: Option<String> = None;
            let mut after_sep = false;
            let mut i = 0;
            while i < rest.len() {
                if !after_sep && rest[i] == "--" {
                    after_sep = true;
                    i += 1;
                    continue;
                }
                if !after_sep {
                    let (flag, inline) = split_flag_value(&rest[i]);
                    match flag {
                        "-h" | "--help" => {
                            println!("usage: utp message (--to-id ID | --to N --expected-id ID) [--from N] [--from-id ID] [--notice-only] [--receipt-id ID] TEXT");
                            return;
                        }
                        "--from" => from_slot = Some(take_i64(rest, &mut i, inline, "--from")),
                        "--from-id" => from_id = Some(take_value(rest, &mut i, inline, "--from-id")),
                        "--to-id" => {
                            let val = take_value(rest, &mut i, inline, "--to-id");
                            if let Some(prev) = &to_id {
                                if prev != val.trim() {
                                    die("utp message: conflicting recipient UUIDs in --to / --to-id");
                                }
                            }
                            to_id = Some(val.trim().to_string());
                        }
                        "--to" => {
                            let val = take_value(rest, &mut i, inline, "--to");
                            if let Some(n) = is_valid_i64(&val) {
                                to_slot = Some(n);
                            } else if is_uuid_like(val.trim()) {
                                if let Some(prev) = &to_id {
                                    if prev != val.trim() {
                                        die("utp message: conflicting recipient UUIDs in --to / --to-id");
                                    }
                                }
                                to_id = Some(val.trim().to_string());
                            } else {
                                die(&format!("utp message: --to must be a terminal UUID or slot number (got {})", val));
                            }
                        }
                        "--notice-only" => { reject_inline(inline, "--notice-only"); notice_only = true; }
                        "--receipt-id" => receipt_id = Some(take_value(rest, &mut i, inline, "--receipt-id")),
                        "--expected-id" => expected_id = Some(take_value(rest, &mut i, inline, "--expected-id")),
                        other if other.starts_with('-') => die(&format!("utp message: unknown option: {}", other)),
                        _ => {
                            if text.is_none() {
                                text = Some(rest[i].clone());
                            } else {
                                die(&format!("utp message: unexpected argument: {}", rest[i]));
                            }
                        }
                    }
                } else if text.is_none() {
                    text = Some(rest[i].clone());
                } else {
                    die(&format!("utp message: unexpected argument: {}", rest[i]));
                }
                i += 1;
            }
            if to_id.is_none() && to_slot.is_none() {
                die("utp message: --to-id ID (or --to N --expected-id ID) is required");
            }
            let Some(msg) = text else { die("utp message: text argument required"); };
            commands::cmd_message(
                from_slot,
                from_id.as_deref(),
                to_slot,
                to_id.as_deref(),
                &msg,
                notice_only,
                expected_id.as_deref(),
                receipt_id.as_deref(),
            );
        }
        "receipt" => {
            let mut rid: Option<String> = None;
            let mut wait: Option<i64> = None;
            let mut until = "recorded".to_string();
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp receipt RECEIPT_ID [--wait 1..120] [--until recorded|read|acknowledged]");
                        return;
                    }
                    "--wait" => wait = Some(take_i64(rest, &mut i, inline, "--wait")),
                    "--until" => until = take_value(rest, &mut i, inline, "--until"),
                    other if other.starts_with('-') => die(&format!("utp receipt: unknown option: {}", other)),
                    _ => {
                        if rid.is_none() {
                            rid = Some(rest[i].clone());
                        } else {
                            die(&format!("utp receipt: unexpected argument: {}", rest[i]));
                        }
                    }
                }
                i += 1;
            }
            if let Some(w) = wait {
                if w < 1 || w > 120 {
                    die("utp receipt: --wait must be between 1 and 120 seconds");
                }
            }
            if until != "recorded" && until != "read" && until != "acknowledged" {
                die("utp receipt: --until must be recorded, read, or acknowledged");
            }
            let Some(id) = rid else { die("utp receipt: receipt_id required"); };
            commands::cmd_receipt(&id, wait, &until);
        }
        "register-manager" => {
            let mut from_slot: Option<i64> = None;
            let mut from_id: Option<String> = None;
            let mut expected_id: Option<String> = None;
            let mut slot: Option<i64> = None;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp register-manager --from-id ID --expected-id ID --slot N [--from N]");
                        return;
                    }
                    "--from" => from_slot = Some(take_i64(rest, &mut i, inline, "--from")),
                    "--from-id" => from_id = Some(take_value(rest, &mut i, inline, "--from-id")),
                    "--expected-id" => expected_id = Some(take_value(rest, &mut i, inline, "--expected-id")),
                    "--slot" => slot = Some(take_i64(rest, &mut i, inline, "--slot")),
                    other => die(&format!("utp register-manager: unknown argument: {}", other)),
                }
                i += 1;
            }
            let Some(fid) = from_id else { die("utp register-manager: --from-id is required"); };
            let Some(eid) = expected_id else { die("utp register-manager: --expected-id is required"); };
            let Some(sl) = slot else { die("utp register-manager: --slot is required"); };
            commands::cmd_register_manager(from_slot, &fid, sl, &eid);
        }
        "task-done" => {
            let mut from_id: Option<String> = None;
            let mut summary: Option<String> = None;
            let mut receipt_id: Option<String> = None;
            let mut expected_id: Option<String> = None;
            let mut from_slot: Option<i64> = None;
            let mut to_slot: Option<i64> = None;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp task-done --from-id ID --summary TEXT [--receipt-id ID] [--from N] [--to N --expected-id ID]");
                        return;
                    }
                    "--from-id" => from_id = Some(take_value(rest, &mut i, inline, "--from-id")),
                    "--summary" => summary = Some(take_value(rest, &mut i, inline, "--summary")),
                    "--receipt-id" => receipt_id = Some(take_value(rest, &mut i, inline, "--receipt-id")),
                    "--expected-id" => expected_id = Some(take_value(rest, &mut i, inline, "--expected-id")),
                    "--from" => from_slot = Some(take_i64(rest, &mut i, inline, "--from")),
                    "--to" => to_slot = Some(take_i64(rest, &mut i, inline, "--to")),
                    other => die(&format!("utp task-done: unknown argument: {}", other)),
                }
                i += 1;
            }
            let Some(fid) = from_id else { die("utp task-done: --from-id is required"); };
            let Some(sum) = summary else { die("utp task-done: --summary is required"); };
            commands::cmd_task_done(
                &fid,
                &sum,
                from_slot,
                to_slot,
                expected_id.as_deref(),
                receipt_id.as_deref(),
            );
        }
        "report" => {
            let mut project: Option<String> = None;
            let mut kind = "report".to_string();
            let mut file: Option<String> = None;
            let mut new_items: Vec<String> = Vec::new();
            let mut changed_items: Vec<String> = Vec::new();
            let mut fixed_items: Vec<String> = Vec::new();
            let mut summary: Option<String> = None;
            let mut route: Option<String> = None;
            let mut user_authorized = false;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp report --project NAME --route ROUTE [--kind report|file|image] [--file PATH] [--new ITEM] [--changed ITEM] [--fixed ITEM] [--summary CAPTION] [--user-authorized]");
                        return;
                    }
                    "--project" => project = Some(take_value(rest, &mut i, inline, "--project")),
                    "--kind" => kind = take_value(rest, &mut i, inline, "--kind"),
                    "--file" => file = Some(take_value(rest, &mut i, inline, "--file")),
                    "--new" => new_items.push(take_value(rest, &mut i, inline, "--new")),
                    "--changed" => changed_items.push(take_value(rest, &mut i, inline, "--changed")),
                    "--fixed" => fixed_items.push(take_value(rest, &mut i, inline, "--fixed")),
                    "--summary" => summary = Some(take_value(rest, &mut i, inline, "--summary")),
                    "--route" => route = Some(take_value(rest, &mut i, inline, "--route")),
                    "--user-authorized" => { reject_inline(inline, "--user-authorized"); user_authorized = true; }
                    other => die(&format!("utp report: unknown argument: {}", other)),
                }
                i += 1;
            }
            if kind != "report" && kind != "file" && kind != "image" {
                die("utp report: --kind must be report, file, or image");
            }
            let Some(proj) = project else { die("utp report: --project is required"); };
            let Some(rt) = route else { die("utp report: --route is required"); };
            hooks::run_report(
                &rt,
                &proj,
                &kind,
                file.as_deref(),
                &new_items,
                &changed_items,
                &fixed_items,
                summary.as_deref(),
                user_authorized,
            );
        }
        "redact" => {
            let mut project: Option<String> = None;
            let mut route: Option<String> = None;
            let mut ids: Vec<i64> = Vec::new();
            let mut reason: Option<String> = None;
            let mut user_authorized = false;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp redact --project NAME --route ROUTE --message-id N [--message-id N ...] --reason TEXT [--user-authorized]");
                        return;
                    }
                    "--project" => project = Some(take_value(rest, &mut i, inline, "--project")),
                    "--route" => route = Some(take_value(rest, &mut i, inline, "--route")),
                    "--message-id" => ids.push(take_i64(rest, &mut i, inline, "--message-id")),
                    "--reason" => reason = Some(take_value(rest, &mut i, inline, "--reason")),
                    "--user-authorized" => { reject_inline(inline, "--user-authorized"); user_authorized = true; }
                    other => die(&format!("utp redact: unknown argument: {}", other)),
                }
                i += 1;
            }
            let Some(proj) = project else { die("utp redact: --project is required"); };
            let Some(rt) = route else { die("utp redact: --route is required"); };
            let Some(rsn) = reason else { die("utp redact: --reason is required"); };
            hooks::run_redact(&rt, &proj, &ids, &rsn, user_authorized);
        }
        "profiles" => {
            if rest.is_empty() || rest[0] == "-h" || rest[0] == "--help" {
                println!("usage: utp profiles {{list|create|remove|hidden|hide|show}}");
                if rest.is_empty() {
                    die_code("", 2);
                }
                return;
            }
            let sub = rest[0].as_str();
            let sub_rest = &rest[1..];
            match sub {
                "list" => {
                    let mut adapter: Option<String> = None;
                    let mut i = 0;
                    while i < sub_rest.len() {
                        let (flag, inline) = split_flag_value(&sub_rest[i]);
                        match flag {
                            "-h" | "--help" => {
                                println!("usage: utp profiles list [--adapter omp]");
                                return;
                            }
                            "--adapter" => adapter = Some(take_value(sub_rest, &mut i, inline, "--adapter")),
                            other => die(&format!("utp profiles list: unknown argument: {}", other)),
                        }
                        i += 1;
                    }
                    if let Some(ref a) = adapter {
                        if a != "omp" {
                            die("utp profiles list: --adapter supports omp only");
                        }
                    }
                    commands::cmd_profiles_list(adapter.as_deref());
                }
                "create" => {
                    let mut adapter: Option<String> = None;
                    let mut pos: Vec<String> = Vec::new();
                    let mut name_opt: Option<String> = None;
                    let mut model_opt: Option<String> = None;
                    let mut thinking_opt: Option<String> = None;
                    let mut title_model: Option<String> = None;
                    let mut routing: Option<String> = None;
                    let mut i = 0;
                    while i < sub_rest.len() {
                        let (flag, inline) = split_flag_value(&sub_rest[i]);
                        match flag {
                            "-h" | "--help" => {
                                println!("usage: utp profiles create --adapter omp NAME MODEL THINKING [--title-model M] [--routing UPSTREAMS]");
                                return;
                            }
                            "--adapter" => adapter = Some(take_value(sub_rest, &mut i, inline, "--adapter")),
                            "--name" => name_opt = Some(take_value(sub_rest, &mut i, inline, "--name")),
                            "--model" => model_opt = Some(take_value(sub_rest, &mut i, inline, "--model")),
                            "--thinking" => thinking_opt = Some(take_value(sub_rest, &mut i, inline, "--thinking")),
                            "--title-model" | "--titleModel" => {
                                title_model = Some(take_value(sub_rest, &mut i, inline, flag))
                            }
                            "--routing" => routing = Some(take_value(sub_rest, &mut i, inline, "--routing")),
                            other if other.starts_with('-') => die(&format!("utp profiles create: unknown option: {}", other)),
                            _ => pos.push(sub_rest[i].clone()),
                        }
                        i += 1;
                    }
                    let name = pos.get(0).map(|s| s.as_str()).or(name_opt.as_deref());
                    let model = pos.get(1).map(|s| s.as_str()).or(model_opt.as_deref());
                    let thinking = pos.get(2).map(|s| s.as_str()).or(thinking_opt.as_deref());
                    commands::cmd_profiles_create(
                        adapter.as_deref(),
                        name,
                        model,
                        thinking,
                        title_model.as_deref(),
                        routing.as_deref(),
                    );
                }
                "remove" => {
                    let mut adapter: Option<String> = None;
                    let mut name: Option<String> = None;
                    let mut i = 0;
                    while i < sub_rest.len() {
                        let (flag, inline) = split_flag_value(&sub_rest[i]);
                        match flag {
                            "-h" | "--help" => {
                                println!("usage: utp profiles remove --adapter omp NAME");
                                return;
                            }
                            "--adapter" => adapter = Some(take_value(sub_rest, &mut i, inline, "--adapter")),
                            other if other.starts_with('-') => die(&format!("utp profiles remove: unknown option: {}", other)),
                            _ => {
                                if name.is_none() {
                                    name = Some(sub_rest[i].clone());
                                } else {
                                    die(&format!("utp profiles remove: unexpected argument: {}", sub_rest[i]));
                                }
                            }
                        }
                        i += 1;
                    }
                    let Some(n) = name else { die("utp profiles remove: name required"); };
                    commands::cmd_profiles_remove(adapter.as_deref(), &n);
                }
                "hidden" => {
                    if sub_rest.iter().any(|a| a == "-h" || a == "--help") {
                        println!("usage: utp profiles hidden");
                        return;
                    }
                    commands::cmd_profiles_visibility("hidden", None, false);
                }
                "hide" | "show" => {
                    let mut target: Option<String> = None;
                    let mut confirm = false;
                    let mut i = 0;
                    while i < sub_rest.len() {
                        let (flag, inline) = split_flag_value(&sub_rest[i]);
                        match flag {
                            "-h" | "--help" => {
                                println!("usage: utp profiles {} HARNESS/PROFILE [--confirm]", sub);
                                return;
                            }
                            "--confirm" => { reject_inline(inline, "--confirm"); confirm = true; }
                            other if other.starts_with('-') => die(&format!("utp profiles {}: unknown option: {}", sub, other)),
                            _ => {
                                if target.is_none() {
                                    target = Some(sub_rest[i].clone());
                                } else {
                                    die(&format!("utp profiles {}: unexpected argument: {}", sub, sub_rest[i]));
                                }
                            }
                        }
                        i += 1;
                    }
                    let _ = inline_dummy();
                    commands::cmd_profiles_visibility(sub, target.as_deref(), confirm);
                }
                other => die(&format!("utp profiles: unknown subcommand: {}", other)),
            }
        }
        "dials" => {
            if rest.is_empty() || rest[0] == "-h" || rest[0] == "--help" {
                println!("usage: utp dials {{list|enable|disable}}");
                if rest.is_empty() {
                    die_code("", 2);
                }
                return;
            }
            let sub = rest[0].as_str();
            let sub_rest = &rest[1..];
            match sub {
                "list" => {
                    if sub_rest.iter().any(|a| a == "-h" || a == "--help") {
                        println!("usage: utp dials list");
                        return;
                    }
                    commands::cmd_dials("list", None, false);
                }
                "enable" | "disable" => {
                    let mut id: Option<String> = None;
                    let mut confirm = false;
                    let mut i = 0;
                    while i < sub_rest.len() {
                        let (flag, inline) = split_flag_value(&sub_rest[i]);
                        match flag {
                            "-h" | "--help" => {
                                println!("usage: utp dials {} ID [--confirm]", sub);
                                return;
                            }
                            "--confirm" => { reject_inline(inline, "--confirm"); confirm = true; }
                            other if other.starts_with('-') => die(&format!("utp dials {}: unknown option: {}", sub, other)),
                            _ => {
                                if id.is_none() {
                                    id = Some(sub_rest[i].clone());
                                } else {
                                    die(&format!("utp dials {}: unexpected argument: {}", sub, sub_rest[i]));
                                }
                            }
                        }
                        i += 1;
                    }
                    let Some(did) = id else { die(&format!("utp dials {}: id required", sub)); };
                    commands::cmd_dials(sub, Some(&did), confirm);
                }
                other => die(&format!("utp dials: unknown subcommand: {}", other)),
            }
        }
        "update" => {
            let mut check = false;
            let mut skip = false;
            let mut auto_mode: Option<String> = None;
            let mut checks_mode: Option<String> = None;
            let mut rollback = false;
            let mut auto_install = false;
            let mut refresh_cache = false;
            let mut actions = 0usize;
            let mut i = 0;
            while i < rest.len() {
                let (flag, inline) = split_flag_value(&rest[i]);
                match flag {
                    "-h" | "--help" => {
                        println!("usage: utp update [--check | --skip | --auto on|off|status | --checks on|off|status | --rollback]");
                        return;
                    }
                    "--check" => { reject_inline(inline, "--check"); check = true; actions += 1; }
                    "--skip" => { reject_inline(inline, "--skip"); skip = true; actions += 1; }
                    "--auto" => { auto_mode = Some(take_value(rest, &mut i, inline, "--auto")); actions += 1; }
                    "--checks" => { checks_mode = Some(take_value(rest, &mut i, inline, "--checks")); actions += 1; }
                    "--rollback" => { reject_inline(inline, "--rollback"); rollback = true; actions += 1; }
                    "--auto-install" => { reject_inline(inline, "--auto-install"); auto_install = true; actions += 1; }
                    "--refresh-cache" => { reject_inline(inline, "--refresh-cache"); refresh_cache = true; actions += 1; }
                    other => die(&format!("utp update: unknown argument: {}", other)),
                }
                i += 1;
            }
            if actions > 1 {
                die("utp update: update options are mutually exclusive");
            }
            let code = update::run_update(
                check,
                skip,
                auto_mode.as_deref(),
                checks_mode.as_deref(),
                rollback,
                auto_install,
                refresh_cache,
            );
            if code != 0 {
                die_code("", code);
            }
        }
        other => {
            die(&format!("utp: unknown command: {} (run 'utp --help')", other));
        }
    }
}

fn inline_dummy() {}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(|s| s.as_str()) == Some("update") {
        update::remove_rollback(false);
        dispatch(&args);
        return;
    }
    update::remove_rollback(false);
    dispatch(&args);
    update::remove_rollback(true);
    update::print_update_notice_if_due();
}

#[test]
fn test_version_parse_and_compare() {
    assert_eq!(util::parse_version("3.0.0"), Some((3, 0, 0)));
    assert_eq!(util::parse_version("v2.10.4"), Some((2, 10, 4)));
    assert_eq!(util::parse_version("2.10.0-rc1"), None);
    assert_eq!(util::parse_version("2.10"), None);
    assert_eq!(util::parse_version("garbage"), None);
    assert!(util::is_newer_version("3.0.1", "3.0.0"));
    assert!(util::is_newer_version("v3.1.0", "3.0.9"));
    assert!(!util::is_newer_version("3.0.0", "3.0.0"));
    assert!(!util::is_newer_version("2.9.9", "3.0.0"));
    assert!(!util::is_newer_version("3.1.0-beta.1", "3.0.0"));
}

#[test]
fn test_validators() {
    assert!(util::is_visibility_id("my-harness.1_a"));
    assert!(!util::is_visibility_id("-bad"));
    assert!(!util::is_visibility_id("Bad"));
    assert!(util::is_valid_route("alerts:main_1.0-a"));
    assert!(!util::is_valid_route("Bad/Route"));
    assert!(util::is_valid_project("my-project-1"));
    assert!(!util::is_valid_project("my_project"));
    assert!(util::is_hex_lower_64("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"));
    assert!(!util::is_hex_lower_64("0123"));
    assert!(!util::is_hex_lower_64("0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"));
    assert!(util::has_control_chars("hi\nbye"));
    assert!(!util::has_control_chars("hi bye"));
    assert_eq!(util::strip_control_chars("a\x1b[31mb"), "a[31mb");
}

#[test]
fn test_report_filters() {
    assert!(hooks::has_technical_report_noise("All tests passed today"));
    assert!(hooks::has_technical_report_noise("Deployed the new build"));
    assert!(hooks::has_technical_report_noise("origin/main updated"));
    assert!(!hooks::has_technical_report_noise("Added dark mode to settings"));
    assert!(hooks::has_commit_id("fixed in abc1234"));
    assert!(!hooks::has_commit_id("fixed in 1234567")); // digits only
    assert!(!hooks::has_commit_id("fixed in abcdefg")); // letters only / non-hex
    assert!(hooks::has_protected_value("password=hunter2"));
    assert!(hooks::has_protected_value("api_key = abc"));
    assert!(hooks::has_protected_value("-----BEGIN OPENSSH PRIVATE KEY-----"));
    assert!(!hooks::has_protected_value("Updated sign-in button spacing"));
    // Every shape of token, one character short of it, and inside a longer word.
    let run = |n: usize| "a1B2c".repeat(n / 5);
    let shapes = [
        (format!("gh{}_", "p"), 20usize, String::new()),
        (format!("github_{}_", "pat"), 20, String::new()),
        (format!("s{}-", "k"), 20, String::new()),
        (format!("xo{}-", "xb"), 10, String::new()),
        (format!("{}:", "123456"), 30, String::new()),
        (format!("ey{}", "J"), 10, format!(".{}.", run(10))),
    ];
    for (head, n, tail) in shapes.iter() {
        assert!(hooks::has_protected_value(&format!("use {}{}{} now", head, run(*n), tail)));
        assert!(!hooks::has_protected_value(&format!("use {}{} now", head, &run(*n)[1..])));
        assert!(!hooks::has_protected_value(&format!("usex{}{}{} now", head, run(*n), tail)));
    }
    let aws = format!("AK{}{}", "IA", "A1B2".repeat(4));
    assert!(hooks::has_protected_value(&aws));
    assert!(!hooks::has_protected_value(&format!("{}x", aws)));
}

#[test]
fn test_update_helpers() {
    let ok = r#"{"tag_name":"v3.1.0","draft":false,"prerelease":false,"body":"New feature"}"#;
    let parsed = update::parse_latest_release_json(ok).unwrap();
    assert_eq!(parsed.0.as_deref(), Some("3.1.0"));
    assert_eq!(parsed.1, "New feature");

    let pre = r#"{"tag_name":"v3.2.0","draft":false,"prerelease":true,"body":"beta"}"#;
    assert_eq!(update::parse_latest_release_json(pre).unwrap().0, None);

    let draft = r#"{"tag_name":"v3.2.0","draft":true,"prerelease":false,"body":"wip"}"#;
    assert_eq!(update::parse_latest_release_json(draft).unwrap().0, None);

    let sums = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  utp-3.1.0-macos-arm64.tar.gz\n";
    assert_eq!(
        update::lookup_checksum(sums, "utp-3.1.0-macos-arm64.tar.gz").as_deref(),
        Some("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    );
    assert_eq!(update::lookup_checksum(sums, "other.tar.gz"), None);
}

#[test]
fn test_uuid_v4_shape() {
    let u = util::new_uuid_v4();
    assert_eq!(u.len(), 36);
    assert_eq!(u.as_bytes()[8], b'-');
    assert_eq!(u.as_bytes()[13], b'-');
    assert_eq!(u.as_bytes()[14], b'4');
    assert_eq!(u.as_bytes()[18], b'-');
    assert_eq!(u.as_bytes()[23], b'-');
}
