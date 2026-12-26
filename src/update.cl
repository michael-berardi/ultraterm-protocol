//! Update contract v1 for the native UTP CLI binary.
//! Uses `curl` (TLS 1.2+, HTTPS-only) for remote checks/downloads — zero libcurl linkage,
//! enabling truly static Linux musl binaries. Never uses the control socket.

use std::fs::OpenOptions;
use std::io::{self, BufRead, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

use serde_json::{Value, json};

use crate::util::{
    CLIENT_VERSION, chmod_mode, expand_user, fd_is_tty, format_single_line_trim,
    format_version_tuple, home_dir, is_hex_lower_64, is_newer_version, now_secs, parse_version,
    real_path, strip_control_chars, write_private,
};

pub const UPDATE_REPO_URL: &str = "https://github.com/michael-berardi/ultraterm-protocol";
pub const UPDATE_USER_AGENT: &str = "utp-update-check";
pub const UPDATE_INTERVAL_SECS: i64 = 24 * 60 * 60;
pub const UPDATE_TIMEOUT_SECS: u64 = 4;
pub const UPDATE_DOWNLOAD_TIMEOUT_SECS: u64 = 30;
pub const UPDATE_MAX_BYTES: usize = 32 * 1024 * 1024;
pub const UPDATE_LOG_LIMIT: usize = 256 * 1024;
pub const ROLLBACK_MAX_AGE_SECS: i64 = 7 * 24 * 60 * 60;
pub const LOCK_STALE_SECS: u64 = 10 * 60;

pub struct UpdateState {
    pub checked_at: i64,
    pub latest: Option<String>,
    pub error: Option<String>,
    pub skip: Option<String>,
    pub auto: bool,
    pub checks: bool,
    pub auto_asked: bool,
    pub notified_version: Option<String>,
    pub notified_at: i64,
    pub install_failed: Option<String>,
    pub install_error: Option<String>,
}

impl UpdateState {
    pub fn default_state() -> UpdateState {
        UpdateState {
            checked_at: 0,
            latest: None,
            error: None,
            skip: None,
            auto: false,
            checks: true,
            auto_asked: false,
            notified_version: None,
            notified_at: 0,
            install_failed: None,
            install_error: None,
        }
    }

    pub fn from_json(v: &Value) -> UpdateState {
        let mut s = UpdateState::default_state();
        if let Some(o) = v.as_object() {
            if let Some(n) = o.get("checkedAt").and_then(|x| x.as_i64()) {
                s.checked_at = n;
            }
            s.latest = o.get("latest").and_then(|x| x.as_str()).map(|x| x.to_string());
            s.error = o.get("error").and_then(|x| x.as_str()).map(|x| x.to_string());
            s.skip = o.get("skip").and_then(|x| x.as_str()).map(|x| x.to_string());
            if let Some(b) = o.get("auto").and_then(|x| x.as_bool()) {
                s.auto = b;
            }
            if let Some(b) = o.get("checks").and_then(|x| x.as_bool()) {
                s.checks = b;
            }
            if let Some(b) = o.get("autoAsked").and_then(|x| x.as_bool()) {
                s.auto_asked = b;
            }
            s.notified_version = o
                .get("notifiedVersion")
                .and_then(|x| x.as_str())
                .map(|x| x.to_string());
            if let Some(n) = o.get("notifiedAt").and_then(|x| x.as_i64()) {
                s.notified_at = n;
            }
            s.install_failed = o
                .get("installFailed")
                .and_then(|x| x.as_str())
                .map(|x| x.to_string());
            s.install_error = o
                .get("installError")
                .and_then(|x| x.as_str())
                .map(|x| x.to_string());
        }
        s
    }

    pub fn to_json(&self) -> Value {
        json!({
            "checkedAt": self.checked_at,
            "latest": self.latest,
            "error": self.error,
            "skip": self.skip,
            "auto": self.auto,
            "checks": self.checks,
            "autoAsked": self.auto_asked,
            "notifiedVersion": self.notified_version,
            "notifiedAt": self.notified_at,
            "installFailed": self.install_failed,
            "installError": self.install_error,
        })
    }
}

pub fn update_dir() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
        if !xdg.is_empty() {
            return PathBuf::from(expand_user(&xdg)).join("utp");
        }
    }
    if cfg!(target_os = "macos") {
        return PathBuf::from(home_dir()).join("Library/Caches/utp");
    }
    PathBuf::from(home_dir()).join(".cache/utp")
}

pub fn update_state_path() -> PathBuf {
    update_dir().join("update.json")
}

pub fn update_log_path() -> PathBuf {
    update_dir().join("update.log")
}

fn update_lock_path() -> PathBuf {
    update_dir().join("update.lock")
}

struct LockGuard {
    path: PathBuf,
}

impl Drop for LockGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

fn acquire_lock() -> Option<LockGuard> {
    let dir = update_dir();
    let _ = std::fs::create_dir_all(&dir);
    let _ = chmod_mode(&dir, 0o700);
    let lock = update_lock_path();
    // Reclaim a stale lock older than LOCK_STALE_SECS.
    if let Ok(meta) = std::fs::symlink_metadata(&lock) {
        let stale = meta
            .modified()
            .ok()
            .and_then(|m| SystemTime::now().duration_since(m).ok())
            .map(|d| d >= Duration::from_secs(LOCK_STALE_SECS))
            .unwrap_or(false);
        if stale {
            let _ = std::fs::remove_file(&lock);
        }
    }
    match OpenOptions::new().write(true).create_new(true).open(&lock) {
        Ok(mut f) => {
            let _ = write!(f, "{}\n", std::process::id());
            let _ = chmod_mode(&lock, 0o600);
            Some(LockGuard { path: lock })
        }
        Err(_) => None,
    }
}

pub fn load_update_state() -> UpdateState {
    let p = update_state_path();
    let Ok(raw) = std::fs::read_to_string(&p) else {
        return UpdateState::default_state();
    };
    let Ok(v) = serde_json::from_str::<Value>(&raw) else {
        return UpdateState::default_state();
    };
    UpdateState::from_json(&v)
}

pub fn save_update_state(state: &UpdateState) -> Result<(), String> {
    let data = serde_json::to_string_pretty(&state.to_json())
        .map_err(|e| format!("failed to serialize update state: {}", e))?;
    write_private(&update_state_path(), data.as_bytes())
}

pub fn log_update(message: &str) {
    let p = update_log_path();
    let mut existing = std::fs::read(&p).unwrap_or_default();
    let cleaned = format_single_line_trim(message, 400);
    let line = format!("{} {}\n", now_secs(), cleaned);
    existing.extend_from_slice(line.as_bytes());
    let start = if existing.len() > UPDATE_LOG_LIMIT {
        existing.len() - UPDATE_LOG_LIMIT
    } else {
        0
    };
    let _ = write_private(&p, &existing[start..]);
}

pub fn platform_tag() -> String {
    let os = if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "linux") {
        "linux"
    } else {
        "unknown"
    };
    let arch = if cfg!(target_arch = "aarch64") {
        "arm64"
    } else if cfg!(target_arch = "x86_64") {
        "x86_64"
    } else {
        "unknown"
    };
    format!("{}-{}", os, arch)
}

pub fn api_url() -> String {
    if let Ok(override_url) = std::env::var("UTP_UPDATE_API") {
        if !override_url.is_empty() {
            return override_url;
        }
    }
    let repo = UPDATE_REPO_URL
        .split_once("github.com/")
        .map(|(_, r)| r)
        .unwrap_or("ultraterm-protocol");
    format!("https://api.github.com/repos/{}/releases/latest", repo)
}

pub fn release_base_for(version: &str) -> String {
    if let Ok(base) = std::env::var("UTP_RELEASE_BASE") {
        if !base.is_empty() {
            return base.trim_end_matches('/').to_string();
        }
    }
    format!("{}/releases/download/v{}", UPDATE_REPO_URL, version)
}

fn find_curl() -> &'static str {
    if Path::new("/usr/bin/curl").is_file() {
        "/usr/bin/curl"
    } else {
        "curl"
    }
}

fn fetch_text_url(url: &str, timeout_secs: u64, max_bytes: usize) -> Result<String, String> {
    if let Some(path) = url.strip_prefix("file://") {
        let bytes = std::fs::read(path).map_err(|e| format!("read failed: {}", e))?;
        if bytes.len() > max_bytes {
            return Err("response exceeded size limit".to_string());
        }
        return String::from_utf8(bytes).map_err(|_| "response is not valid UTF-8".to_string());
    }
    if !url.starts_with("https://") {
        return Err("refusing non-HTTPS update URL".to_string());
    }
    let out = Command::new(find_curl())
        .args([
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--tlsv1.2",
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--max-redirs",
            "5",
            "--max-time",
            &timeout_secs.to_string(),
            "--max-filesize",
            &max_bytes.to_string(),
            "--user-agent",
            UPDATE_USER_AGENT,
            "--",
            url,
        ])
        .output()
        .map_err(|e| format!("curl failed to run: {}", e))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let msg = err.trim();
        return Err(if msg.is_empty() {
            format!("curl exited with status {}", out.status.code().unwrap_or(1))
        } else {
            format_single_line_trim(msg, 200)
        });
    }
    if out.stdout.len() > max_bytes {
        return Err("response exceeded size limit".to_string());
    }
    String::from_utf8(out.stdout).map_err(|_| "response is not valid UTF-8".to_string())
}

fn download_url_to_file(url: &str, dest: &Path, timeout_secs: u64) -> Result<(), String> {
    if let Some(path) = url.strip_prefix("file://") {
        let bytes = std::fs::read(path).map_err(|e| format!("read failed: {}", e))?;
        if bytes.len() > UPDATE_MAX_BYTES {
            return Err("archive exceeded size limit".to_string());
        }
        std::fs::write(dest, &bytes).map_err(|e| format!("write failed: {}", e))?;
        return Ok(());
    }
    if !url.starts_with("https://") {
        return Err("refusing non-HTTPS download URL".to_string());
    }
    let out = Command::new(find_curl())
        .args([
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--tlsv1.2",
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--max-redirs",
            "5",
            "--max-time",
            &timeout_secs.to_string(),
            "--max-filesize",
            &UPDATE_MAX_BYTES.to_string(),
            "--user-agent",
            UPDATE_USER_AGENT,
            "--output",
            &dest.to_string_lossy(),
            "--",
            url,
        ])
        .output()
        .map_err(|e| format!("curl failed to run: {}", e))?;
    if !out.status.success() {
        let _ = std::fs::remove_file(dest);
        let err = String::from_utf8_lossy(&out.stderr);
        let msg = err.trim();
        return Err(if msg.is_empty() {
            format!("download failed (curl status {})", out.status.code().unwrap_or(1))
        } else {
            format_single_line_trim(msg, 200)
        });
    }
    Ok(())
}

pub fn parse_latest_release_json(body: &str) -> Result<(Option<String>, String), String> {
    let val: Value =
        serde_json::from_str(body).map_err(|_| "invalid release metadata JSON".to_string())?;
    let obj = val
        .as_object()
        .ok_or_else(|| "invalid release metadata object".to_string())?;
    if obj.get("draft").and_then(|v| v.as_bool()) == Some(true)
        || obj.get("prerelease").and_then(|v| v.as_bool()) == Some(true)
    {
        return Ok((None, String::new()));
    }
    let tag = obj.get("tag_name").and_then(|v| v.as_str()).unwrap_or("");
    let Some(ver) = parse_version(tag) else {
        return Ok((None, String::new()));
    };
    let notes = obj
        .get("body")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    Ok((Some(format_version_tuple(ver)), notes))
}

pub fn fetch_latest_release() -> Result<(Option<String>, String), String> {
    let body = fetch_text_url(&api_url(), UPDATE_TIMEOUT_SECS, 2 * 1024 * 1024)?;
    parse_latest_release_json(&body)
}

pub fn refresh_update_state(state: &mut UpdateState) -> String {
    let checked_at = now_secs();
    let (latest, error, notes) = match fetch_latest_release() {
        Ok((l, n)) => (l, None, n),
        Err(err) => (state.latest.clone(), Some(format_single_line_trim(&err, 200)), String::new()),
    };
    // Re-read preferences so concurrent --auto off / --checks off / --skip is never overwritten.
    let mut fresh = load_update_state();
    fresh.checked_at = checked_at;
    fresh.latest = latest.clone();
    fresh.error = error.clone();
    state.checked_at = checked_at;
    state.latest = latest;
    state.error = error;
    if let Err(e) = save_update_state(&fresh) {
        if state.error.is_none() {
            state.error = Some(format_single_line_trim(&e, 200));
        }
    }
    notes
}

pub fn update_checks_silenced() -> bool {
    if !fd_is_tty(1) || !fd_is_tty(2) {
        return true;
    }
    for key in ["CI", "CLAUDECODE"] {
        if let Ok(v) = std::env::var(key) {
            if !v.is_empty() {
                return true;
            }
        }
    }
    if std::env::var("UTP_NO_UPDATE_CHECK").ok().as_deref() == Some("1") {
        return true;
    }
    false
}

pub fn current_client() -> PathBuf {
    if let Ok(override_path) = std::env::var("UTP_CLIENT_PATH") {
        if !override_path.is_empty() {
            return PathBuf::from(expand_user(&override_path));
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Ok(real) = real_path(&exe) {
            return real;
        }
        return exe;
    }
    PathBuf::from("utp")
}

/// Returns `(manager_name, optional_upgrade_cmd)`. None cmd means update externally.
pub fn client_manager(path: &Path) -> Option<(&'static str, Option<Vec<String>>)> {
    let s = path.to_string_lossy();
    let managed_suffix = "/.ultraterm/bin/utp";
    if s.ends_with(managed_suffix) {
        return Some(("UltraTerm", None));
    }
    if s.contains("/Cellar/utp/") || s.contains("/opt/homebrew/bin/utp") {
        return Some((
            "Homebrew",
            Some(vec!["brew".to_string(), "upgrade".to_string(), "utp".to_string()]),
        ));
    }
    if let Some(parent) = path.parent() {
        let mut cur = Some(parent);
        for _ in 0..4 {
            if let Some(dir) = cur {
                if dir.join(".git").exists() && dir.join("clack.toml").exists() {
                    return Some(("git checkout (update and rebuild from source)", None));
                }
                cur = dir.parent();
            }
        }
    }
    None
}

pub fn lookup_checksum(sums_text: &str, filename: &str) -> Option<String> {
    for line in sums_text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(hash_raw) = parts.next() else {
            continue;
        };
        let Some(name_raw) = parts.next() else {
            continue;
        };
        let name = name_raw.strip_prefix('*').unwrap_or(name_raw);
        let hash = hash_raw.to_lowercase();
        if name == filename && is_hex_lower_64(&hash) {
            return Some(hash);
        }
    }
    None
}

pub fn previous_path(target: &Path) -> PathBuf {
    let mut s = target.to_string_lossy().to_string();
    s.push_str(".previous");
    PathBuf::from(s)
}

fn installer_home_for(target: &Path) -> Option<PathBuf> {
    let rel = target.parent()?;
    if !rel.join(".utp-installed").is_file() {
        return None;
    }
    let home = rel.parent()?;
    if home.join("current").exists() || std::fs::symlink_metadata(home.join("current")).is_ok() {
        return Some(home.to_path_buf());
    }
    None
}

fn swap_symlink(dest: &Path, link: &Path) -> Result<(), String> {
    let parent = link
        .parent()
        .ok_or_else(|| format!("no parent for {}", link.display()))?;
    let tmp = parent.join(format!(".link.tmp.{}", std::process::id()));
    let _ = std::fs::remove_file(&tmp);
    std::os::unix::fs::symlink(dest, &tmp)
        .map_err(|e| format!("cannot create symlink {}: {}", tmp.display(), e))?;
    std::fs::rename(&tmp, link).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        format!("cannot swap symlink {}: {}", link.display(), e)
    })
}

fn prune_old_releases(home: &Path, keep_current: &Path, keep_previous: Option<&Path>) {
    let Ok(entries) = std::fs::read_dir(home) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&p) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.is_dir() || !p.join(".utp-installed").is_file() {
            continue;
        }
        if p == keep_current {
            continue;
        }
        if keep_previous == Some(p.as_path()) {
            continue;
        }
        let _ = std::fs::remove_dir_all(&p);
    }
}

fn is_binary_signed(path: &Path) -> bool {
    if !cfg!(target_os = "macos") {
        return false;
    }
    let out = Command::new("codesign")
        .args([
            "--verify",
            "--strict",
            "-R",
            "=identifier \"utp\" and anchor apple generic and certificate leaf[subject.OU] = \"T63VT9UAY2\"",
            &path.to_string_lossy(),
        ])
        .output();
    match out {
        Ok(o) => o.status.success(),
        Err(_) => false,
    }
}

fn verify_macos_signature(bin: &Path) -> Result<(), String> {
    if !cfg!(target_os = "macos") {
        return Ok(());
    }
    let v = Command::new("codesign")
        .args([
            "--verify",
            "--strict",
            "-R",
            "=identifier \"utp\" and anchor apple generic and certificate leaf[subject.OU] = \"T63VT9UAY2\"",
            &bin.to_string_lossy(),
        ])
        .output()
        .map_err(|e| format!("codesign failed to run: {}", e))?;
    if !v.status.success() {
        return Err("downloaded binary failed macOS code signature verification".to_string());
    }
    let s = Command::new("spctl")
        .args(["-a", "-t", "install", &bin.to_string_lossy()])
        .output()
        .map_err(|e| format!("spctl failed to run: {}", e))?;
    if !s.status.success() {
        return Err("downloaded binary is not accepted by Gatekeeper".to_string());
    }
    Ok(())
}

pub fn install_release_archive(version: &str, target: &Path) -> Result<(), String> {
    let base = release_base_for(version);
    let platform = platform_tag();
    let archive_name = format!("utp-{}-{}.tar.gz", version, platform);
    let sums_url = format!("{}/SHA256SUMS", base);
    let archive_url = format!("{}/{}", base, archive_name);

    let sums_text = fetch_text_url(&sums_url, UPDATE_DOWNLOAD_TIMEOUT_SECS, 1024 * 1024)?;
    let expected = lookup_checksum(&sums_text, &archive_name)
        .ok_or_else(|| format!("no valid checksum for {} in SHA256SUMS", archive_name))?;

    let tmp_dir = std::env::temp_dir().join(format!("utp-update-{}-{}", std::process::id(), now_secs()));
    std::fs::create_dir_all(&tmp_dir)
        .map_err(|e| format!("cannot create temp directory: {}", e))?;
    let _ = chmod_mode(&tmp_dir, 0o700);

    let result = (|| -> Result<(), String> {
        let archive_path = tmp_dir.join(&archive_name);
        download_url_to_file(&archive_url, &archive_path, UPDATE_DOWNLOAD_TIMEOUT_SECS)?;
        let bytes = std::fs::read(&archive_path)
            .map_err(|e| format!("cannot read downloaded archive: {}", e))?;
        let actual = std::crypto::sha256::hex(&bytes);
        if actual != expected {
            return Err(format!(
                "checksum mismatch for {} (expected {}, got {})",
                archive_name, expected, actual
            ));
        }

        let unpack_dir = tmp_dir.join("unpack");
        std::fs::create_dir_all(&unpack_dir)
            .map_err(|e| format!("cannot create unpack directory: {}", e))?;
        let tar_out = Command::new("tar")
            .args([
                "-xzf",
                &archive_path.to_string_lossy(),
                "-C",
                &unpack_dir.to_string_lossy(),
            ])
            .output()
            .map_err(|e| format!("tar failed: {}", e))?;
        if !tar_out.status.success() {
            return Err(format!("cannot unpack {}", archive_name));
        }

        let candidate = unpack_dir.join("utp");
        if !candidate.is_file() {
            return Err(format!("{} does not contain a utp binary", archive_name));
        }
        chmod_mode(&candidate, 0o755)?;

        let enforce_codesign = cfg!(target_os = "macos")
            && (is_binary_signed(target) || base.starts_with(UPDATE_REPO_URL));
        if enforce_codesign {
            verify_macos_signature(&candidate)?;
        }

        let ver_out = Command::new(&candidate)
            .arg("--version")
            .output()
            .map_err(|e| format!("downloaded binary failed to run: {}", e))?;
        if !ver_out.status.success() {
            return Err("downloaded binary exited nonzero for --version".to_string());
        }
        let ver_text = String::from_utf8_lossy(&ver_out.stdout);
        let expected_ver = format!("utp {}", version);
        if ver_text.trim() != expected_ver {
            return Err(format!(
                "downloaded binary reports '{}', expected '{}'",
                ver_text.trim(),
                expected_ver
            ));
        }

        let parent = target
            .parent()
            .ok_or_else(|| format!("no parent directory for {}", target.display()))?;
        if let Some(home) = installer_home_for(target) {
            let rel = home.join(version);
            let stage = home.join(format!(".utp-stage-{}", std::process::id()));
            std::fs::create_dir_all(&stage)
                .map_err(|e| format!("cannot create staging directory: {}", e))?;
            let staged_bin = stage.join("utp");
            let install_res = (|| -> Result<(), String> {
                std::fs::copy(&candidate, &staged_bin)
                    .map_err(|e| format!("cannot stage replacement: {}", e))?;
                chmod_mode(&staged_bin, 0o755)?;
                let marker = format!(
                    "installed by utp update\nversion={}\nhome={}\n",
                    version,
                    home.display()
                );
                std::fs::write(stage.join(".utp-installed"), marker)
                    .map_err(|e| format!("cannot write install marker: {}", e))?;
                if rel.exists() {
                    if !rel.join(".utp-installed").is_file() {
                        return Err(format!("{} was not created by the utp installer", rel.display()));
                    }
                    std::fs::rename(&staged_bin, rel.join("utp"))
                        .map_err(|e| format!("cannot replace {}: {}", rel.display(), e))?;
                    let _ = std::fs::remove_dir_all(&stage);
                } else {
                    std::fs::rename(&stage, &rel)
                        .map_err(|e| format!("cannot install {}: {}", rel.display(), e))?;
                }
                if parent != rel {
                    swap_symlink(parent, &home.join("previous"))?;
                }
                swap_symlink(&rel, &home.join("current"))?;
                prune_old_releases(&home, &rel, Some(parent));
                Ok(())
            })();
            if install_res.is_err() {
                let _ = std::fs::remove_dir_all(&stage);
            }
            return install_res;
        }

        let stage = parent.join(format!(".utp.new.{}", std::process::id()));
        let prev = previous_path(target);
        let mut created_prev = false;
        let single_res = (|| -> Result<(), String> {
            std::fs::copy(&candidate, &stage)
                .map_err(|e| format!("cannot stage replacement: {}", e))?;
            chmod_mode(&stage, 0o755)?;
            if target.exists() {
                let _ = std::fs::remove_file(&prev);
                std::fs::copy(target, &prev)
                    .map_err(|e| format!("cannot preserve rollback copy: {}", e))?;
                created_prev = true;
                chmod_mode(&prev, 0o755)?;
            }
            std::fs::rename(&stage, target)
                .map_err(|e| format!("atomic swap failed: {}", e))?;
            Ok(())
        })();
        if single_res.is_err() {
            let _ = std::fs::remove_file(&stage);
            if created_prev {
                let _ = std::fs::remove_file(&prev);
            }
        }
        single_res
    })();

    let _ = std::fs::remove_dir_all(&tmp_dir);
    result
}

pub fn remove_rollback(after_success: bool) {
    let Some(_guard) = acquire_lock() else {
        return;
    };
    let target = current_client();
    if let Some(home) = installer_home_for(&target) {
        let cur_link = home.join("current");
        let Ok(live_rel) = std::fs::read_link(&cur_link) else {
            return;
        };
        let prev_link = home.join("previous");
        if let Ok(meta) = std::fs::symlink_metadata(&prev_link) {
            let too_old = meta
                .modified()
                .ok()
                .and_then(|m| SystemTime::now().duration_since(m).ok())
                .map(|d| d >= Duration::from_secs(ROLLBACK_MAX_AGE_SECS as u64))
                .unwrap_or(false);
            // Only remove rollback after a successful run of the CURRENT active version, or when aged out.
            let is_live_process = target.parent().map(|p| p == live_rel.as_path()).unwrap_or(false)
                || real_path(&live_rel).ok().as_deref() == target.parent();
            if (after_success && is_live_process) || too_old {
                let _ = std::fs::remove_file(&prev_link);
                let keep_dir = real_path(&live_rel).unwrap_or(live_rel);
                prune_old_releases(&home, &keep_dir, None);
            }
        }
        return;
    }
    let prev = previous_path(&target);
    let Ok(meta) = std::fs::symlink_metadata(&prev) else {
        return;
    };
    if !meta.is_file() {
        return;
    }
    if after_success {
        let _ = std::fs::remove_file(&prev);
        return;
    }
    if let Ok(mtime) = meta.modified() {
        if let Ok(elapsed) = SystemTime::now().duration_since(mtime) {
            if elapsed >= Duration::from_secs(ROLLBACK_MAX_AGE_SECS as u64) {
                let _ = std::fs::remove_file(&prev);
            }
        }
    }
}

fn ask_yes_no(prompt: &str, default_yes: bool) -> bool {
    let mut stderr = io::stderr();
    let _ = write!(stderr, "{}", prompt);
    let _ = stderr.flush();
    let mut line = String::new();
    let stdin = io::stdin();
    let mut locked = stdin.lock();
    if locked.read_line(&mut line).is_err() {
        return false;
    }
    let trimmed = line.trim().to_lowercase();
    if trimmed.is_empty() {
        return default_yes;
    }
    trimmed == "y" || trimmed == "yes"
}

fn spawn_detached(flag: &str) {
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let _ = Command::new(exe)
        .args(["update", flag])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
}

pub fn run_refresh_cache() -> i32 {
    let Some(_guard) = acquire_lock() else {
        return 0;
    };
    let mut state = load_update_state();
    if !state.checks {
        return 0;
    }
    let now = now_secs();
    if now - state.checked_at < UPDATE_INTERVAL_SECS {
        return 0;
    }
    let _ = refresh_update_state(&mut state);
    if state.error.is_some() { 1 } else { 0 }
}

pub fn run_auto_install() -> i32 {
    let Some(_guard) = acquire_lock() else {
        return 0;
    };
    let target = current_client();
    // Never auto-install over any managed installation (UltraTerm, Homebrew, git checkout).
    if client_manager(&target).is_some() {
        return 0;
    }
    let mut state = load_update_state();
    if !state.checks || !state.auto {
        return 0;
    }
    let Some(latest) = state.latest.clone() else {
        return 0;
    };
    if !is_newer_version(&latest, CLIENT_VERSION) {
        return 0;
    }
    if state.skip.as_deref() == Some(latest.as_str()) {
        return 0;
    }
    if state.install_failed.as_deref() == Some(latest.as_str()) {
        return 0;
    }
    match install_release_archive(&latest, &target) {
        Ok(()) => {
            let mut fresh = load_update_state();
            fresh.install_failed = None;
            fresh.install_error = None;
            let _ = save_update_state(&fresh);
            log_update(&format!("installed utp {}; it applies on the next run", latest));
            0
        }
        Err(cause) => {
            let mut fresh = load_update_state();
            fresh.install_failed = Some(latest.clone());
            fresh.install_error = Some(format_single_line_trim(&cause, 200));
            let _ = save_update_state(&fresh);
            log_update(&format!("automatic install of utp {} failed: {}", latest, cause));
            1
        }
    }
}

pub fn print_update_notice_if_due() {
    if update_checks_silenced() {
        return;
    }
    let target = current_client();
    let manager = client_manager(&target);
    if let Some((_, None)) = manager {
        // Managed externally (UltraTerm or git checkout): stay silent.
        return;
    }
    let mut state = load_update_state();
    if !state.checks {
        return;
    }
    let now = now_secs();
    if now - state.checked_at >= UPDATE_INTERVAL_SECS {
        // Non-blocking: refresh in a detached background process; never stall foreground exit.
        spawn_detached("--refresh-cache");
        return;
    }
    if state.error.is_some() {
        return;
    }
    let Some(latest) = state.latest.clone() else {
        return;
    };
    if !is_newer_version(&latest, CLIENT_VERSION) {
        return;
    }
    if state.skip.as_deref() == Some(latest.as_str()) {
        return;
    }
    // Only spawn auto-install for self-managed installs (never Homebrew or other managers).
    if manager.is_none() && state.auto && state.install_failed.as_deref() != Some(latest.as_str()) {
        spawn_detached("--auto-install");
        return;
    }
    if state.notified_version.as_deref() == Some(latest.as_str())
        && now - state.notified_at < UPDATE_INTERVAL_SECS
    {
        return;
    }
    if let Some(_guard) = acquire_lock() {
        let mut fresh = load_update_state();
        if fresh.checks && fresh.skip.as_deref() != Some(latest.as_str()) {
            fresh.notified_version = Some(latest.clone());
            fresh.notified_at = now;
            let _ = save_update_state(&fresh);
        }
    }

    let is_self_managed = manager.is_none();
    let cmd = match manager {
        Some((_, Some(args))) => args.join(" "),
        _ => "utp update".to_string(),
    };
    eprintln!(
        "utp {} available (you have {}) · run: {}",
        latest, CLIENT_VERSION, cmd
    );
    if is_self_managed {
        eprintln!("turn on automatic updates: utp update --auto on · skip: utp update --skip");
    } else {
        eprintln!("skip: utp update --skip");
    }
}

pub fn run_update(
    check: bool,
    skip: bool,
    auto_mode: Option<&str>,
    checks_mode: Option<&str>,
    rollback: bool,
    auto_install: bool,
    refresh_cache: bool,
) -> i32 {
    if refresh_cache {
        return run_refresh_cache();
    }
    if auto_install {
        return run_auto_install();
    }

    let target = current_client();
    let manager = client_manager(&target);
    let mut state = load_update_state();

    if rollback {
        let Some(_guard) = acquire_lock() else {
            eprintln!("utp update: another update operation is running; try again");
            return 1;
        };
        if let Some(home) = installer_home_for(&target) {
            let prev_link = home.join("previous");
            let Ok(old_dir) = std::fs::read_link(&prev_link) else {
                eprintln!("utp update: no previous client to restore");
                return 1;
            };
            if !old_dir.join("utp").is_file() {
                eprintln!("utp update: no previous client to restore");
                return 1;
            }
            if let Err(e) = swap_symlink(&old_dir, &home.join("current")) {
                eprintln!("utp update: rollback failed: {}", e);
                return 1;
            }
            let _ = std::fs::remove_file(&prev_link);
            prune_old_releases(&home, &old_dir, None);
            let mut fresh = load_update_state();
            fresh.skip = Some(CLIENT_VERSION.to_string());
            if let Err(e) = save_update_state(&fresh) {
                eprintln!("utp update: restored previous client, but could not save skip state: {}", e);
                return 1;
            }
            println!("restored the previous client; utp {} is skipped", CLIENT_VERSION);
            return 0;
        }
        let prev = previous_path(&target);
        if !prev.is_file() {
            eprintln!("utp update: no previous client to restore");
            return 1;
        }
        if let Err(e) = std::fs::rename(&prev, &target) {
            eprintln!("utp update: rollback failed: {}", e);
            return 1;
        }
        let mut fresh = load_update_state();
        fresh.skip = Some(CLIENT_VERSION.to_string());
        if let Err(e) = save_update_state(&fresh) {
            eprintln!("utp update: restored previous client, but could not save skip state: {}", e);
            return 1;
        }
        println!("restored the previous client; utp {} is skipped", CLIENT_VERSION);
        return 0;
    }

    if let Some(mode) = auto_mode {
        if mode == "status" {
            println!("automatic updates: {}", if state.auto { "on" } else { "off" });
            if let Some(ref err) = state.install_error {
                if state.install_failed.is_some() {
                    println!("last automatic install failed: {}", err);
                }
            }
            return 0;
        }
        if mode == "on" {
            let Some(_guard) = acquire_lock() else {
                eprintln!("utp update: another update operation is running; try again");
                return 1;
            };
            let mut fresh = load_update_state();
            fresh.auto = true;
            fresh.auto_asked = true;
            fresh.install_failed = None;
            fresh.install_error = None;
            if let Err(e) = save_update_state(&fresh) {
                eprintln!("utp update: failed to save update preference: {}", e);
                return 1;
            }
            println!("automatic updates: on");
            return 0;
        }
        if mode == "off" {
            let dir = update_dir();
            if let Ok(meta) = std::fs::symlink_metadata(&dir) {
                if !meta.is_dir() {
                    eprintln!("utp update: cache path {} is not a directory", dir.display());
                    return 1;
                }
            } else if let Some(parent) = dir.parent() {
                if let Ok(pm) = std::fs::symlink_metadata(parent) {
                    if !pm.is_dir() {
                        eprintln!("utp update: cache path {} is not a directory", parent.display());
                        return 1;
                    }
                }
            }
            let Some(_guard) = acquire_lock() else {
                eprintln!("utp update: another update operation is running; try again");
                return 1;
            };
            let fresh_off = load_update_state();
            for p in [update_state_path(), update_log_path()] {
                if std::fs::symlink_metadata(&p).is_ok() {
                    if let Err(e) = std::fs::remove_file(&p) {
                        eprintln!("utp update: failed to remove {}: {}", p.display(), e);
                        return 1;
                    }
                }
            }
            if !fresh_off.checks {
                let mut kept = UpdateState::default_state();
                kept.checks = false;
                kept.auto_asked = true;
                if let Err(e) = save_update_state(&kept) {
                    eprintln!("utp update: failed to preserve --checks off state: {}", e);
                    return 1;
                }
            } else {
                let _ = std::fs::remove_dir(&dir);
            }
            println!("automatic updates: off; update state removed");
            return 0;
        }
        eprintln!("utp update: --auto must be on, off, or status");
        return 1;
    }

    if let Some(mode) = checks_mode {
        if mode != "status" {
            if mode != "on" && mode != "off" {
                eprintln!("utp update: --checks must be on, off, or status");
                return 1;
            }
            let Some(_guard) = acquire_lock() else {
                eprintln!("utp update: another update operation is running; try again");
                return 1;
            };
            let mut fresh = load_update_state();
            fresh.checks = mode == "on";
            if let Err(e) = save_update_state(&fresh) {
                eprintln!("utp update: failed to save update preference: {}", e);
                return 1;
            }
            state.checks = fresh.checks;
        }
        println!("update checks: {}", if state.checks { "on" } else { "off" });
        return 0;
    }

    // Check managed-install ownership before making a remote request for explicit installs.
    if !check && !skip {
        if let Some((name, None)) = manager {
            eprintln!(
                "utp update: this client is managed by {}; update {} instead",
                name, name
            );
            return 1;
        }
    }

    let notes = if skip
        && state
            .latest
            .as_deref()
            .map(|l| is_newer_version(l, CLIENT_VERSION))
            .unwrap_or(false)
        && state.error.is_none()
    {
        String::new()
    } else {
        let Some(_guard) = acquire_lock() else {
            eprintln!("utp update: another update operation is running; try again");
            return 1;
        };
        refresh_update_state(&mut state)
    };

    if let Some(ref err) = state.error {
        eprintln!("utp update: check failed: {}", err);
        return 1;
    }
    let latest = match state.latest.clone() {
        Some(l) if is_newer_version(&l, CLIENT_VERSION) => l,
        _ => {
            println!("utp {} is current", CLIENT_VERSION);
            return 0;
        }
    };
    if skip {
        let Some(_guard) = acquire_lock() else {
            eprintln!("utp update: another update operation is running; try again");
            return 1;
        };
        let mut fresh = load_update_state();
        fresh.skip = Some(latest.clone());
        if let Err(e) = save_update_state(&fresh) {
            eprintln!("utp update: failed to save skip preference: {}", e);
            return 1;
        }
        println!("utp {} skipped; a newer release will notify again", latest);
        return 0;
    }
    println!("utp {} → {}", CLIENT_VERSION, latest);
    let mut shown = 0usize;
    for line in notes.lines() {
        let cleaned = strip_control_chars(line);
        let trimmed = cleaned.trim();
        if trimmed.is_empty() {
            continue;
        }
        let clipped: String = trimmed.chars().take(160).collect();
        println!("  {}", clipped);
        shown += 1;
        if shown >= 6 {
            break;
        }
    }
    if check {
        return 10;
    }
    let interactive = fd_is_tty(0) && fd_is_tty(1);
    if interactive && !ask_yes_no(&format!("Install {} now? [Y/n] ", latest), true) {
        return 0;
    }
    if let Some((_, Some(args))) = manager {
        let status = Command::new(&args[0]).args(&args[1..]).status();
        return match status {
            Ok(s) => s.code().unwrap_or(1),
            Err(e) => {
                eprintln!("utp update: failed to run {}: {}", args[0], e);
                1
            }
        };
    }
    let Some(_guard) = acquire_lock() else {
        eprintln!("utp update: another update is already running");
        return 1;
    };
    if let Err(err) = install_release_archive(&latest, &target) {
        eprintln!("utp update: {}; the installed client is unchanged", err);
        return 1;
    }
    println!(
        "installed utp {}; undo with: utp update --rollback",
        latest
    );
    let pre_prompt = load_update_state();
    if interactive && !pre_prompt.auto && !pre_prompt.auto_asked {
        let want_auto = ask_yes_no("Install future updates automatically? [y/N] ", false);
        let mut fresh = load_update_state();
        fresh.auto = want_auto;
        fresh.auto_asked = true;
        if let Err(e) = save_update_state(&fresh) {
            eprintln!("utp update: installed {}, but failed to save auto-update preference: {}", latest, e);
            return 1;
        }
    }
    0
}
