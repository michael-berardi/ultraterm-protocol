//! Local report and redact hook execution with strict validation and safety filters.

use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::process::{Command, Stdio};

use serde_json::{Value, json};

use crate::util::{
    MAX_REPORT_ITEMS, MAX_REPORT_ITEM_CHARS, MAX_SECTION_ITEMS, current_uid, die, die_code,
    is_valid_project, is_valid_route, real_path, report_hook_path,
};

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn contains_phrase_word_boundary(haystack_lower: &str, phrase: &str) -> bool {
    let h = haystack_lower.as_bytes();
    let p = phrase.as_bytes();
    if p.is_empty() || p.len() > h.len() {
        return false;
    }
    let mut i = 0usize;
    while i + p.len() <= h.len() {
        if &h[i..i + p.len()] == p {
            let left_ok = i == 0 || !is_word_byte(h[i - 1]);
            let right_ok = i + p.len() == h.len() || !is_word_byte(h[i + p.len()]);
            if left_ok && right_ok {
                return true;
            }
        }
        i += 1;
    }
    false
}

fn is_ws(b: u8) -> bool {
    b == b' ' || b == b'\t' || b == b'\r' || b == b'\n'
}

fn contains_tests_passed(h_lower: &str) -> bool {
    let b = h_lower.as_bytes();
    for needle in ["tests", "test"] {
        let n = needle.as_bytes();
        let mut i = 0usize;
        while i + n.len() < b.len() {
            if &b[i..i + n.len()] == n && (i == 0 || !is_word_byte(b[i - 1])) {
                let mut j = i + n.len();
                let saw_ws = j < b.len() && is_ws(b[j]);
                while j < b.len() && is_ws(b[j]) {
                    j += 1;
                }
                if saw_ws && j + 6 <= b.len() && &b[j..j + 6] == b"passed" {
                    if j + 6 == b.len() || !is_word_byte(b[j + 6]) {
                        return true;
                    }
                }
            }
            i += 1;
        }
    }
    false
}

fn contains_testing_done(h_lower: &str) -> bool {
    let b = h_lower.as_bytes();
    let n = b"testing";
    let mut i = 0usize;
    while i + n.len() < b.len() {
        if &b[i..i + n.len()] == n && (i == 0 || !is_word_byte(b[i - 1])) {
            let mut j = i + n.len();
            let saw_ws = j < b.len() && is_ws(b[j]);
            while j < b.len() && is_ws(b[j]) {
                j += 1;
            }
            if saw_ws {
                for word in ["passed", "completed"] {
                    let w = word.as_bytes();
                    if j + w.len() <= b.len() && &b[j..j + w.len()] == w {
                        if j + w.len() == b.len() || !is_word_byte(b[j + w.len()]) {
                            return true;
                        }
                    }
                }
            }
        }
        i += 1;
    }
    false
}

pub fn has_technical_report_noise(text: &str) -> bool {
    let lower = text.to_lowercase();
    let phrases = [
        "verified",
        "verification",
        "rollback",
        "commit",
        "sha",
        "origin/main",
        "deploy",
        "deployed",
        "deployment",
        "test suite",
        "pytest",
        "vitest",
        "eslint",
        "typescript",
        "cloudflare worker",
        "internal workflow",
        "build workflow",
        "version id",
    ];
    for p in &phrases {
        if contains_phrase_word_boundary(&lower, p) {
            return true;
        }
    }
    contains_tests_passed(&lower) || contains_testing_done(&lower)
}

pub fn has_commit_id(text: &str) -> bool {
    let b = text.as_bytes();
    let mut i = 0usize;
    while i < b.len() {
        if b[i].is_ascii_hexdigit() && (i == 0 || !is_word_byte(b[i - 1])) {
            let mut j = i;
            let mut has_digit = false;
            let mut has_alpha = false;
            while j < b.len() && b[j].is_ascii_hexdigit() {
                if b[j].is_ascii_digit() {
                    has_digit = true;
                } else {
                    has_alpha = true;
                }
                j += 1;
            }
            let len = j - i;
            let right_ok = j == b.len() || !is_word_byte(b[j]);
            if right_ok && len >= 7 && len <= 40 && has_digit && has_alpha {
                return true;
            }
            i = j;
        } else {
            i += 1;
        }
    }
    false
}

fn count_run(b: &[u8], start: usize, pred: &dyn Fn(u8) -> bool) -> usize {
    let mut j = start;
    while j < b.len() && pred(b[j]) {
        j += 1;
    }
    j - start
}

pub fn has_protected_value(text: &str) -> bool {
    if text.contains("-----BEGIN ") && text.contains("PRIVATE KEY-----") {
        let b = text.as_bytes();
        let mut idx = 0usize;
        while let Some(rel) = text[idx..].find("-----BEGIN ") {
            let pos = idx + rel + 11;
            if let Some(end_rel) = text[pos..].find("PRIVATE KEY-----") {
                let label = &text[pos..pos + end_rel];
                if label.bytes().all(|ch| ch.is_ascii_uppercase() || ch == b' ') {
                    return true;
                }
            }
            idx = pos;
        }
    }

    let b = text.as_bytes();
    for i in 0..b.len() {
        let wb = i == 0 || !is_word_byte(b[i - 1]);
        if wb {
            // gh[pousr]_[A-Za-z0-9]{20,}
            if i + 4 < b.len()
                && b[i] == b'g'
                && b[i + 1] == b'h'
                && (b[i + 2] == b'p'
                    || b[i + 2] == b'o'
                    || b[i + 2] == b'u'
                    || b[i + 2] == b's'
                    || b[i + 2] == b'r')
                && b[i + 3] == b'_'
            {
                if count_run(b, i + 4, &|c| c.is_ascii_alphanumeric()) >= 20 {
                    return true;
                }
            }
            // github_pat_\w{20,}
            if i + 11 < b.len() && &b[i..i + 11] == b"github_pat_" {
                if count_run(b, i + 11, &is_word_byte) >= 20 {
                    return true;
                }
            }
            // sk-[A-Za-z0-9_-]{20,}
            if i + 3 < b.len() && &b[i..i + 3] == b"sk-" {
                if count_run(b, i + 3, &|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-') >= 20
                {
                    return true;
                }
            }
            // xox[abeprs]-[A-Za-z0-9-]{10,}
            if i + 5 < b.len()
                && b[i] == b'x'
                && b[i + 1] == b'o'
                && b[i + 2] == b'x'
                && matches!(b[i + 3], b'a' | b'b' | b'e' | b'p' | b'r' | b's')
                && b[i + 4] == b'-'
            {
                if count_run(b, i + 5, &|c| c.is_ascii_alphanumeric() || c == b'-') >= 10 {
                    return true;
                }
            }
            // AKIA[0-9A-Z]{16}
            if i + 20 <= b.len() && &b[i..i + 4] == b"AKIA" {
                let run = count_run(b, i + 4, &|c| c.is_ascii_digit() || c.is_ascii_uppercase());
                if run >= 16 && (i + 20 == b.len() || !is_word_byte(b[i + 20])) {
                    return true;
                }
            }
            // \d{6,}:[A-Za-z0-9_-]{30,}
            if b[i].is_ascii_digit() {
                let dlen = count_run(b, i, &|c| c.is_ascii_digit());
                if dlen >= 6 && i + dlen + 1 < b.len() && b[i + dlen] == b':' {
                    if count_run(
                        b,
                        i + dlen + 1,
                        &|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-',
                    ) >= 30
                    {
                        return true;
                    }
                }
            }
            // eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.
            if i + 3 < b.len() && &b[i..i + 3] == b"eyJ" {
                let p1 = count_run(b, i + 3, &|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-');
                let dot1 = i + 3 + p1;
                if p1 >= 10 && dot1 < b.len() && b[dot1] == b'.' {
                    let p2 = count_run(
                        b,
                        dot1 + 1,
                        &|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-',
                    );
                    let dot2 = dot1 + 1 + p2;
                    if p2 >= 10 && dot2 < b.len() && b[dot2] == b'.' {
                        return true;
                    }
                }
            }
        }
    }

    // (?i:\b(?:password|passwd|secret|token|api[_-]?key)\s*=\s*\S)
    let lower = text.to_lowercase();
    let lb = lower.as_bytes();
    let keys = ["password", "passwd", "secret", "token", "api_key", "api-key", "apikey"];
    for key in &keys {
        let kb = key.as_bytes();
        let mut i = 0usize;
        while i + kb.len() < lb.len() {
            if &lb[i..i + kb.len()] == kb && (i == 0 || !is_word_byte(lb[i - 1])) {
                let mut j = i + kb.len();
                while j < lb.len() && is_ws(lb[j]) {
                    j += 1;
                }
                if j < lb.len() && lb[j] == b'=' {
                    j += 1;
                    while j < lb.len() && is_ws(lb[j]) {
                        j += 1;
                    }
                    if j < lb.len() && !is_ws(lb[j]) {
                        return true;
                    }
                }
            }
            i += 1;
        }
    }

    false
}

fn strip_bullet_prefix(s: &str) -> &str {
    let mut chars = s.chars();
    let Some(first) = chars.next() else {
        return s;
    };
    if first == '-' || first == '*' || first == '•' {
        let rest = chars.as_str();
        return rest.trim_start();
    }
    s
}

pub fn normalize_report_items(values: &[String], name: &str) -> Vec<String> {
    let mut items: Vec<String> = Vec::new();
    let mut seen: Vec<String> = Vec::new();
    for raw in values {
        let text = raw.trim();
        if text.chars().any(|c| matches!(c, '\n' | '\r' | '\x0b' | '\x0c' | '\x1c' | '\x1d' | '\x1e' | '\u{0085}' | '\u{2028}' | '\u{2029}')) {
            die(&format!("utp report: --{} items must stay on a single line", name));
        }
        let cleaned = strip_bullet_prefix(text).trim();
        let char_count = cleaned.chars().count();
        if char_count == 0 || char_count > MAX_REPORT_ITEM_CHARS {
            die(&format!(
                "utp report: --{} items must contain 1-{} characters",
                name, MAX_REPORT_ITEM_CHARS
            ));
        }
        if has_technical_report_noise(cleaned) || has_commit_id(cleaned) {
            die(&format!(
                "utp report: --{} contains technical workflow noise",
                name
            ));
        }
        if has_protected_value(cleaned) {
            die(&format!("utp report: --{} contains a protected value", name));
        }
        let key = cleaned.to_lowercase();
        if !seen.iter().any(|s| s == &key) {
            seen.push(key);
            items.push(cleaned.to_string());
        }
    }
    if items.len() > MAX_SECTION_ITEMS {
        die(&format!(
            "utp report: --{} accepts at most {} items",
            name, MAX_SECTION_ITEMS
        ));
    }
    items
}

pub fn validate_route_project(command: &str, route: &str, project: &str, user_authorized: bool) {
    if !user_authorized {
        die(&format!(
            "utp {}: --user-authorized is required after explicit user permission",
            command
        ));
    }
    if !is_valid_route(route) {
        die(&format!(
            "utp {}: route must use lowercase letters, numbers, dots, colons, underscores, or hyphens",
            command
        ));
    }
    if !is_valid_project(project) {
        die(&format!(
            "utp {}: project must use lowercase letters, numbers, and hyphens",
            command
        ));
    }
}

pub fn run_hook(command: &str, payload: &Value) {
    let raw_hook = report_hook_path();
    let hook_res = real_path(Path::new(&raw_hook));
    if hook_res.is_err() {
        die(&format!("utp {}: hook not found at {}; install a user-owned executable hook", command, raw_hook));
    }
    let hook = hook_res.unwrap();
    let details_res = std::fs::metadata(&hook);
    if details_res.is_err() {
        die(&format!("utp {}: hook not found at {}; install a user-owned executable hook", command, raw_hook));
    }
    let details = details_res.unwrap();
    let Some(parent_path) = hook.parent() else {
        die(&format!("utp {}: hook has no parent directory", command));
    };
    let parent_res = std::fs::metadata(parent_path);
    if parent_res.is_err() {
        die(&format!("utp {}: hook directory must be current-user-owned and private (chmod 700)", command));
    }
    let parent = parent_res.unwrap();
    let uid = current_uid();
    if parent.uid() != uid || (parent.mode() & 0o077) != 0 {
        die(&format!(
            "utp {}: hook directory must be current-user-owned and private (chmod 700)",
            command
        ));
    }
    if !details.is_file() || details.uid() != uid {
        die(&format!(
            "utp {}: hook must be a regular file owned by the current user",
            command
        ));
    }
    if (details.mode() & 0o022) != 0 || (details.mode() & 0o111) == 0 {
        die(&format!(
            "utp {}: hook must be executable and not group/world writable",
            command
        ));
    }

    let body_res = serde_json::to_string(payload);
    if body_res.is_err() {
        die(&format!("utp {}: failed to serialize hook payload", command));
    }
    let body = body_res.unwrap();
    let child_res = Command::new(&hook).stdin(Stdio::piped()).spawn();
    if let Err(e) = child_res {
        die(&format!("utp {}: failed to start hook: {}", command, e));
    }
    let mut child = child_res.unwrap();
    let mut write_err: Option<String> = None;
    if let Some(mut stdin) = child.stdin.take() {
        if let Err(e) = stdin.write_all(body.as_bytes()) {
            write_err = Some(format!("stdin write failed: {}", e));
        } else if let Err(e) = stdin.flush() {
            write_err = Some(format!("stdin flush failed: {}", e));
        }
    }
    let status_res = child.wait();
    if let Err(e) = status_res {
        die(&format!("utp {}: failed waiting for hook: {}", command, e));
    }
    let status = status_res.unwrap();
    if let Some(we) = write_err {
        die(&format!("utp {}: incomplete hook delivery ({}); do not retry automatically", command, we));
    }
    if !status.success() {
        die_code("", status.code().unwrap_or(1));
    }
}

pub fn run_redact(route: &str, project: &str, message_ids: &[i64], reason: &str, user_authorized: bool) {
    validate_route_project("redact", route, project, user_authorized);
    let mut ids: Vec<i64> = message_ids.to_vec();
    ids.sort();
    ids.dedup();
    if ids.is_empty() || ids.len() > 20 {
        die("utp redact: provide 1-20 --message-id values");
    }
    if ids.iter().any(|&i| i <= 0) {
        die("utp redact: message IDs must be positive integers");
    }
    let reason_trimmed = reason.trim();
    let rlen = reason_trimmed.chars().count();
    if rlen == 0 || rlen > 300 {
        die("utp redact: --reason must contain 1-300 characters");
    }
    let payload = json!({
        "op": "redact",
        "project": project,
        "route": route,
        "message_ids": ids,
        "reason": reason_trimmed,
    });
    run_hook("redact", &payload);
}

pub fn run_report(
    route: &str,
    project: &str,
    kind: &str,
    file: Option<&str>,
    new_items: &[String],
    changed_items: &[String],
    fixed_items: &[String],
    summary: Option<&str>,
    user_authorized: bool,
) {
    validate_route_project("report", route, project, user_authorized);
    if kind == "report" {
        if file.is_some() {
            die("utp report: --file only applies to --kind file|image");
        }
        if summary.is_some() {
            die("utp report: --summary only applies to --kind file|image");
        }
        let new = normalize_report_items(new_items, "new");
        let changed = normalize_report_items(changed_items, "changed");
        let fixed = normalize_report_items(fixed_items, "fixed");
        if new.is_empty() && changed.is_empty() && fixed.is_empty() {
            die("utp report: provide at least one --new, --changed, or --fixed item");
        }
        if new.len() + changed.len() + fixed.len() > MAX_REPORT_ITEMS {
            die(&format!(
                "utp report: structured updates accept at most {} items",
                MAX_REPORT_ITEMS
            ));
        }
        let payload = json!({
            "project": project,
            "kind": kind,
            "route": route,
            "new": new,
            "changed": changed,
            "fixed": fixed,
        });
        run_hook("report", &payload);
    } else {
        if !new_items.is_empty() || !changed_items.is_empty() || !fixed_items.is_empty() {
            die("utp report: --new/--changed/--fixed only apply to text reports");
        }
        let Some(file_arg) = file.filter(|f| !f.is_empty()) else {
            die(&format!("utp report: --kind {} requires --file PATH", kind));
        };
        let caption = summary.unwrap_or("").trim();
        if caption.chars().count() > 1024 {
            die("utp report: caption (--summary) must contain at most 1024 characters");
        }
        let expanded = crate::util::expand_user(file_arg);
        let path_res = real_path(Path::new(&expanded));
        if path_res.is_err() {
            die(&format!("utp report: file not found: {}", file_arg));
        }
        let path = path_res.unwrap();
        let info_res = std::fs::metadata(&path);
        if info_res.is_err() {
            die(&format!("utp report: file not found: {}", file_arg));
        }
        let info = info_res.unwrap();
        if !info.is_file() {
            die("utp report: --file must be a regular file");
        }
        if info.len() == 0 {
            die("utp report: --file must not be empty");
        }
        if info.len() > 45 * 1024 * 1024 {
            die("utp report: --file exceeds the 45 MiB delivery limit");
        }
        let payload = json!({
            "project": project,
            "kind": kind,
            "route": route,
            "summary": caption,
            "file": path.to_string_lossy().to_string(),
        });
        run_hook("report", &payload);
    }
}
