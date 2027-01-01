//! Pure helpers, validators, contracts, and platform utilities for UTP.

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const CLIENT_VERSION: &str = "3.0.6";
pub const MAX_REQUEST_BYTES: usize = 65536;
pub const MAX_REPLY_BYTES: usize = 1024 * 1024;
pub const MAX_REPORT_ITEMS: usize = 24;
pub const MAX_SECTION_ITEMS: usize = 12;
pub const MAX_REPORT_ITEM_CHARS: usize = 240;

#[axiom]
extern "C" {
    fn isatty(fd: i32) -> i32;
    fn getuid() -> u32;
    #[link_name("signal")]
    fn signal(sig: i32, handler: fn(i32)) -> usize;
}

pub const SIGINT_NUM: i32 = 2;
pub const SIGTERM_NUM: i32 = 15;
static CANCEL_REQUESTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

fn handle_cancel_signal(_sig: i32) {
    CANCEL_REQUESTED.store(true, std::sync::atomic::Ordering::SeqCst);
}

pub fn install_cancel_handlers() {
    CANCEL_REQUESTED.store(false, std::sync::atomic::Ordering::SeqCst);
    unsafe {
        let _ = signal(SIGINT_NUM, handle_cancel_signal);
        let _ = signal(SIGTERM_NUM, handle_cancel_signal);
    }
}

pub fn cancel_requested() -> bool {
    CANCEL_REQUESTED.load(std::sync::atomic::Ordering::SeqCst)
}

pub fn fd_is_tty(fd: i32) -> bool {
    unsafe { isatty(fd) != 0 }
}

pub fn current_uid() -> u32 {
    unsafe { getuid() }
}

pub fn now_secs() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_secs() as i64,
        Err(_) => 0,
    }
}

pub fn now_ms() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_millis() as i64,
        Err(_) => 0,
    }
}

pub fn home_dir() -> String {
    if let Ok(h) = std::env::var("HOME") {
        if !h.is_empty() {
            return h;
        }
    }
    "/".to_string()
}

pub fn expand_user(path: &str) -> String {
    if path == "~" {
        return home_dir();
    }
    if let Some(rest) = path.strip_prefix("~/") {
        let mut out = home_dir();
        if !out.ends_with('/') {
            out.push('/');
        }
        out.push_str(rest);
        return out;
    }
    path.to_string()
}

pub fn socket_path() -> String {
    if let Ok(override_path) = std::env::var("UTP_SOCKET") {
        if !override_path.is_empty() {
            return expand_user(&override_path);
        }
    }
    expand_user("~/.ultraterm/utp.sock")
}

pub fn report_hook_path() -> String {
    if let Ok(override_path) = std::env::var("UTP_REPORT_HOOK") {
        if !override_path.is_empty() {
            return expand_user(&override_path);
        }
    }
    expand_user("~/.ultraterm/report-hook")
}

pub fn chmod_mode(path: &Path, mode: u32) -> Result<(), String> {
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
        .map_err(|e| format!("chmod failed: {}", e))
}

pub fn write_private(path: &Path, data: &[u8]) -> Result<(), String> {
    let parent = path
        .parent()
        .ok_or_else(|| format!("no parent directory for {}", path.display()))?;
    std::fs::create_dir_all(parent).map_err(|e| format!("cannot create {}: {}", parent.display(), e))?;
    let _ = chmod_mode(parent, 0o700);
    let pid = std::process::id();
    let tmp = parent.join(format!(
        ".{}.tmp.{}",
        path.file_name().and_then(|n| n.to_str()).unwrap_or("utp"),
        pid
    ));
    std::fs::write(&tmp, data).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        format!("cannot write {}: {}", tmp.display(), e)
    })?;
    if let Err(e) = chmod_mode(&tmp, 0o600) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = std::fs::rename(&tmp, path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("cannot replace {}: {}", path.display(), e));
    }
    Ok(())
}

/// Returns true for ASCII control chars (0x00..=0x1f, 0x7f) and C1 controls (0x80..=0x9f).
#[total]
pub fn is_control_char(c: char) -> bool {
    let code = c as u32;
    code < 0x20 || (code >= 0x7f && code <= 0x9f)
}

pub fn has_control_chars(s: &str) -> bool {
    s.chars().any(is_control_char)
}

pub fn strip_control_chars(s: &str) -> String {
    s.chars().filter(|c| !is_control_char(*c)).collect()
}

pub fn is_printable_line(value: &str, maximum: usize) -> bool {
    !value.is_empty() && value.chars().count() <= maximum && !has_control_chars(value)
}

pub fn is_lower_alnum(c: char) -> bool {
    (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
}

pub fn is_visibility_id(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    let first = bytes[0] as char;
    if !is_lower_alnum(first) {
        return false;
    }
    for &b in &bytes[1..] {
        let c = b as char;
        if !(is_lower_alnum(c) || c == '.' || c == '_' || c == '-') {
            return false;
        }
    }
    true
}

pub fn is_valid_route(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 128 {
        return false;
    }
    let first = bytes[0] as char;
    if !is_lower_alnum(first) {
        return false;
    }
    for &b in &bytes[1..] {
        let c = b as char;
        if !(is_lower_alnum(c) || c == '.' || c == '_' || c == ':' || c == '-') {
            return false;
        }
    }
    true
}

pub fn is_valid_project(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    let first = bytes[0] as char;
    if !is_lower_alnum(first) {
        return false;
    }
    for &b in &bytes[1..] {
        let c = b as char;
        if !(is_lower_alnum(c) || c == '-') {
            return false;
        }
    }
    true
}

/// Parses a stable `x.y.z` or `vx.y.z` version string strictly.
pub fn parse_version(raw: &str) -> Option<(u64, u64, u64)> {
    let trimmed = raw.trim();
    let s = trimmed.strip_prefix('v').unwrap_or(trimmed);
    let parts: Vec<&str> = s.split('.').collect();
    if parts.len() != 3 {
        return None;
    }
    let mut nums: [u64; 3] = [0, 0, 0];
    for (i, p) in parts.iter().enumerate() {
        if p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        nums[i] = p.parse::<u64>().ok()?;
    }
    Some((nums[0], nums[1], nums[2]))
}

pub fn compare_versions(a: (u64, u64, u64), b: (u64, u64, u64)) -> i64 {
    if a.0 != b.0 {
        return if a.0 > b.0 { 1 } else { -1 };
    }
    if a.1 != b.1 {
        return if a.1 > b.1 { 1 } else { -1 };
    }
    if a.2 != b.2 {
        return if a.2 > b.2 { 1 } else { -1 };
    }
    0
}

pub fn is_newer_version(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some(new), Some(old)) => compare_versions(new, old) > 0,
        _ => false,
    }
}

pub fn format_version_tuple(v: (u64, u64, u64)) -> String {
    format!("{}.{}.{}", v.0, v.1, v.2)
}

#[total]
pub fn is_hex_lower_64(s: &str) -> bool {
    if s.len() != 64 {
        return false;
    }
    s.bytes().all(|b| (b >= b'0' && b <= b'9') || (b >= b'a' && b <= b'f'))
}

pub fn hex_nibble(n: u8) -> char {
    if n < 10 {
        (b'0' + n) as char
    } else {
        (b'a' + (n - 10)) as char
    }
}

/// Generates a random RFC 4122 version 4 UUID using /dev/urandom.
pub fn new_uuid_v4() -> String {
    let mut raw = [0u8; 16];
    let mut got = false;
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        use std::io::Read;
        if f.read_exact(&mut raw).is_ok() {
            got = true;
        }
    }
    if !got {
        // Fallback deterministic-unique mix only if /dev/urandom is unavailable.
        let t = now_ms() as u64;
        let p = std::process::id() as u64;
        let h = std::crypto::sha256::hex(format!("{}:{}:{}", t, p, raw[0]).as_bytes());
        let hb = h.as_bytes();
        for i in 0..16 {
            let hi = hb[i * 2];
            let lo = hb[i * 2 + 1];
            let hv = if hi <= b'9' { hi - b'0' } else { hi - b'a' + 10 };
            let lv = if lo <= b'9' { lo - b'0' } else { lo - b'a' + 10 };
            raw[i] = (hv << 4) | lv;
        }
    }
    raw[6] = (raw[6] & 0x0f) | 0x40;
    raw[8] = (raw[8] & 0x3f) | 0x80;
    let mut out = String::with_capacity(36);
    for (i, b) in raw.iter().enumerate() {
        if i == 4 || i == 6 || i == 8 || i == 10 {
            out.push('-');
        }
        out.push(hex_nibble(b >> 4));
        out.push(hex_nibble(b & 0x0f));
    }
    out
}

pub fn die(msg: &str) -> ! {
    eprintln!("{}", msg);
    std::process::exit(1);
}

pub fn die_code(msg: &str, code: i32) -> ! {
    if !msg.is_empty() {
        eprintln!("{}", msg);
    }
    std::process::exit(code);
}

pub fn is_read_only_metadata(meta: &std::fs::Metadata) -> bool {
    meta.mode() & 0o222 == 0
}

pub fn path_is_inside(candidate: &Path, root: &Path) -> bool {
    candidate.starts_with(root)
}

pub fn real_path(p: &Path) -> Result<PathBuf, String> {
    std::fs::canonicalize(p).map_err(|e| format!("{}: {}", p.display(), e))
}

pub fn file_exists_any(p: &Path) -> bool {
    std::fs::symlink_metadata(p).is_ok()
}

pub fn is_uuid_like(s: &str) -> bool {
    let b = s.as_bytes();
    if b.len() != 36 {
        return false;
    }
    for (idx, ch) in b.iter().enumerate() {
        if idx == 8 || idx == 13 || idx == 18 || idx == 23 {
            if *ch != b'-' {
                return false;
            }
        } else if !ch.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

pub fn dynamic_tmux_identity() -> Option<(i64, String)> {
    let pane = std::env::var("TMUX_PANE").ok()?;
    if pane.is_empty() {
        return None;
    }
    let tmux_bin = std::env::var("TMUX_BIN")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "tmux".to_string());
    let mut cmd = std::process::Command::new(&tmux_bin);
    let tmux_env_missing = std::env::var("TMUX").ok().map(|v| v.is_empty()).unwrap_or(true);
    if tmux_env_missing {
        if let Ok(sock) = std::env::var("ULTRATERM_TMUX_SOCKET") {
            if !sock.is_empty() {
                cmd.args(["-S", &sock]);
            }
        }
    }
    let mut child = cmd
        .args(["display-message", "-p", "-t", &pane, "#{session_name}\t#{@ultraterm-session-id}"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .ok()?;
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(1);
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break st,
            Ok(None) => {
                if std::time::Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    if !status.success() {
        return None;
    }
    let mut stdout_buf = String::new();
    if let Some(mut out_pipe) = child.stdout.take() {
        use std::io::Read;
        let _ = out_pipe.read_to_string(&mut stdout_buf);
    }
    let line = stdout_buf.trim_end_matches(|c| c == '\n' || c == '\r');
    let mut parts = line.splitn(2, '\t');
    let name = parts.next()?.trim();
    let session_id = parts.next().unwrap_or("").trim().to_string();
    let suffix = name.strip_prefix("ultraterm-matrix-")?;
    if suffix.is_empty() || suffix.starts_with('0') || !suffix.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let slot = suffix.parse::<i64>().ok()?;
    if !(1..=32).contains(&slot) {
        return None;
    }
    Some((slot, session_id))
}

pub fn dynamic_tmux_slot() -> Option<i64> {
    dynamic_tmux_identity().map(|(slot, _)| slot)
}

pub fn caller_slot(explicit: Option<i64>, command: &str) -> i64 {
    if let Some((live, _)) = dynamic_tmux_identity() {
        if let Some(s) = explicit {
            if s != live {
                eprintln!(
                    "utp {}: --from {} is stale (this pane is now slot {}); using live slot {}",
                    command, s, live, live
                );
            }
        }
        return live;
    }
    if let Some(s) = explicit {
        return s;
    }
    if let Ok(pane) = std::env::var("TMUX_PANE") {
        if !pane.is_empty() {
            die(&format!(
                "utp {}: cannot resolve current tmux slot; pass --from explicitly",
                command
            ));
        }
    }
    let slot = std::env::var("ULTRATERM_SLOT")
        .ok()
        .and_then(|v| v.trim().parse::<i64>().ok())
        .unwrap_or(0);
    if slot <= 0 {
        die(&format!(
            "utp {}: run inside an UltraTerm session or pass --from",
            command
        ));
    }
    slot
}

pub fn caller_identity(
    explicit_slot: Option<i64>,
    explicit_id: Option<&str>,
    command: &str,
) -> (i64, Option<String>) {
    if let Some((live_slot, live_id)) = dynamic_tmux_identity() {
        if let Some(s) = explicit_slot {
            if s != live_slot {
                eprintln!(
                    "utp {}: --from {} is stale (this pane is now slot {}); using live slot {}",
                    command, s, live_slot, live_slot
                );
            }
        }
        if !live_id.is_empty() {
            if let Some(eid) = explicit_id {
                if !eid.is_empty() && eid != live_id {
                    die(&format!(
                        "utp {}: --from-id {} does not match this pane's terminalId {}",
                        command, eid, live_id
                    ));
                }
            }
            return (live_slot, Some(live_id));
        }
        return (
            live_slot,
            explicit_id.filter(|v| !v.is_empty()).map(|v| v.to_string()),
        );
    }
    let slot = caller_slot(explicit_slot, command);
    (
        slot,
        explicit_id.filter(|v| !v.is_empty()).map(|v| v.to_string()),
    )
}

/// Resolve an explicit target slot (e.g. `switch-profile --slot N`), falling back
/// to the live pane slot only when no explicit target was supplied.
pub fn target_slot(explicit: Option<i64>, command: &str) -> i64 {
    if let Some(s) = explicit {
        return s;
    }
    caller_slot(None, command)
}

pub fn optional_caller_slot() -> Option<i64> {
    if let Some(s) = dynamic_tmux_slot() {
        return Some(s);
    }
    let slot = std::env::var("ULTRATERM_SLOT")
        .ok()
        .and_then(|v| v.trim().parse::<i64>().ok())?;
    if slot > 0 { Some(slot) } else { None }
}

pub fn format_single_line_trim(s: &str, max_chars: usize) -> String {
    let cleaned = strip_control_chars(s);
    let trimmed = cleaned.trim();
    let mut out = String::new();
    for (i, c) in trimmed.chars().enumerate() {
        if i >= max_chars {
            break;
        }
        out.push(c);
    }
    out
}

pub fn parse_positive_u64(s: &str) -> Option<u64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<u64>().ok()
}

pub fn is_valid_i64(s: &str) -> Option<i64> {
    s.trim().parse::<i64>().ok()
}
