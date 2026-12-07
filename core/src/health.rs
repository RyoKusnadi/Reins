use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use crate::board::{
    load_board, now_epoch, safe_git, save_board, BoardLock,
};
use crate::json::{self, Value};

const SIGKILL: i32 = 9;

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

pub fn parse_iso_utc_epoch(raw: &str) -> Option<u64> {
    let clean = raw.trim();
    if clean.len() < 19 {
        return None;
    }
    let y: i64 = clean.get(0..4)?.parse().ok()?;
    let m: i64 = clean.get(5..7)?.parse().ok()?;
    let d: i64 = clean.get(8..10)?.parse().ok()?;
    let hh: i64 = clean.get(11..13)?.parse().ok()?;
    let mm: i64 = clean.get(14..16)?.parse().ok()?;
    let ss: i64 = clean.get(17..19)?.parse().ok()?;

    let y_adj = y - if m <= 2 { 1 } else { 0 };
    let era = if y_adj >= 0 { y_adj } else { y_adj - 399 } / 400;
    let yoe = y_adj - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    let secs = days * 86400 + hh * 3600 + mm * 60 + ss;
    u64::try_from(secs).ok()
}

fn check_worker_pid(pid: i64) -> (bool, bool) {
    if pid <= 1 {
        return (false, false);
    }
    let pid_str = pid.to_string();
    let Ok(out) = Command::new("/bin/ps")
        .args(["-p", &pid_str, "-o", "lstart=,command="])
        .output()
    else {
        return (false, false);
    };
    if !out.status.success() {
        return (false, false);
    }
    let cmd = String::from_utf8_lossy(&out.stdout);
    let matches_worker = cmd.contains("run-job")
        || cmd.contains("reins-board")
        || cmd.contains("claude")
        || cmd.contains("agy")
        || cmd.contains("sleep");
    (true, matches_worker)
}

fn kill_worker_tree(pid: i64) {
    if pid <= 1 {
        return;
    }
    let raw = pid as i32;
    unsafe {
        let _ = kill(-raw, SIGKILL);
        let _ = kill(raw, SIGKILL);
    }
    std::thread::sleep(Duration::from_millis(80));
}

fn clean_dirty_worktree(repo: &Path, job: &str) {
    let wt = repo.join(".reins").join("jobs").join(job);
    if wt.is_dir() {
        let _ = safe_git(&wt, &["reset", "--hard", "HEAD"]);
        let _ = safe_git(&wt, &["clean", "-fd"]);
    }
}

pub fn run_health(repo: &Path, stale_seconds: u64) -> Result<Value, String> {
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    let now = now_epoch();
    let mut working = Vec::new();
    let mut restarted = Vec::new();
    let mut parked = Vec::new();

    for job in &mut board.jobs {
        if !matches!(
            job.status.as_str(),
            "claimed" | "building" | "checking" | "review"
        ) {
            continue;
        }
        let hb_path = repo
            .join(".reins")
            .join("runtime")
            .join(&job.id)
            .join("heartbeat.json");
        let hb_val = fs::read_to_string(&hb_path)
            .ok()
            .and_then(|t| json::parse(&t).ok());

        let (pid, stage, hb_epoch) = match &hb_val {
            Some(v) => (
                v.get("pid").and_then(|x| x.as_i64()).unwrap_or(0),
                v.get("stage").and_then(|x| x.as_str()).unwrap_or("").to_string(),
                v.get("updated_at")
                    .and_then(|x| x.as_str())
                    .and_then(parse_iso_utc_epoch)
                    .unwrap_or(0),
            ),
            None => (0, String::new(), job.updated_at),
        };

        if matches!(stage.as_str(), "verified" | "stopped") {
            continue;
        }

        let (alive, matches_worker) = check_worker_pid(pid);
        let fresh = hb_epoch > 0 && now.saturating_sub(hb_epoch) <= stale_seconds;
        if alive && matches_worker && fresh {
            working.push(Value::Str(job.id.clone()));
            continue;
        }
        if hb_val.is_none() && now.saturating_sub(job.updated_at) <= stale_seconds {
            working.push(Value::Str(job.id.clone()));
            continue;
        }

        if alive && matches_worker {
            kill_worker_tree(pid);
        }

        let state_path = repo.join(".reins").join("state").join(format!("{}.json", job.id));
        let is_active = fs::read_to_string(&state_path)
            .ok()
            .and_then(|t| json::parse(&t).ok())
            .and_then(|v| v.get("status").and_then(|s| s.as_str().map(str::to_string)))
            .map(|s| s == "active")
            .unwrap_or(false);

        if is_active {
            let stop_check = repo.join(".agents").join("skills").join("gates").join("stop-check");
            let plan_path = repo.join("plans").join(&job.id).join("plan.md");
            let sc_out = Command::new(&stop_check)
                .env("REINS_MAIN", repo)
                .arg(&job.id)
                .arg("--plan")
                .arg(&plan_path)
                .output()
                .map_err(|e| format!("run stop-check: {e}"))?;

            if !sc_out.status.success() {
                clean_dirty_worktree(repo, &job.id);
                job.status = "parked".to_string();
                job.owner = None;
                job.note = String::from_utf8_lossy(&sc_out.stdout).trim().to_string();
                job.updated_at = now_epoch();
                parked.push(Value::Str(job.id.clone()));
                continue;
            }

            let job_state = repo.join(".agents").join("skills").join("gates").join("job-state");
            let rs_out = Command::new(&job_state)
                .env("REINS_MAIN", repo)
                .args(["restart", &job.id])
                .output()
                .map_err(|e| format!("run job-state restart: {e}"))?;
            if !rs_out.status.success() {
                job.status = "parked".to_string();
                job.owner = None;
                job.note = String::from_utf8_lossy(&rs_out.stderr).trim().to_string();
                job.updated_at = now_epoch();
                parked.push(Value::Str(job.id.clone()));
                continue;
            }
        }

        clean_dirty_worktree(repo, &job.id);
        job.status = "ready".to_string();
        job.owner = None;
        job.updated_at = now_epoch();
        restarted.push(Value::Str(job.id.clone()));
    }

    save_board(repo, &board)?;
    let mut out = BTreeMap::new();
    out.insert("working".to_string(), Value::Array(working));
    out.insert("restarted".to_string(), Value::Array(restarted));
    out.insert("parked".to_string(), Value::Array(parked));
    Ok(Value::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso_timestamp_parses_accurately() {
        assert_eq!(parse_iso_utc_epoch("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(parse_iso_utc_epoch("2020-01-01T00:00:00+00:00"), Some(1577836800));
    }
}
