//! Minimal deterministic flag parser helpers for UTP CLI.

use crate::util::die;

/// Split `--flag=value` into `("--flag", Some("value"))`.
pub fn split_flag_value(arg: &str) -> (&str, Option<&str>) {
    if arg.starts_with("--") {
        if let Some(pos) = arg.find('=') {
            return (&arg[..pos], Some(&arg[pos + 1..]));
        }
    }
    (arg, None)
}

/// Reject inline values on boolean flags (e.g. `--confirm=false`).
pub fn reject_inline(inline: Option<&str>, flag: &str) {
    if let Some(v) = inline {
        die(&format!("utp: boolean option {} does not take a value (got '{}')", flag, v));
    }
}

pub fn take_value(args: &[String], idx: &mut usize, inline: Option<&str>, flag: &str) -> String {
    if let Some(v) = inline {
        return v.to_string();
    }
    if *idx + 1 >= args.len() {
        die(&format!("utp: option {} requires a value", flag));
    }
    *idx += 1;
    args[*idx].clone()
}

pub fn take_i64(args: &[String], idx: &mut usize, inline: Option<&str>, flag: &str) -> i64 {
    let raw = take_value(args, idx, inline, flag);
    match raw.trim().parse::<i64>() {
        Ok(n) => n,
        Err(_) => die(&format!("utp: invalid integer for {}: {}", flag, raw)),
    }
}
