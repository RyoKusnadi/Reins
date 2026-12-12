use std::collections::BTreeMap;
use std::fs;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use crate::board::{claim_job, safe_git, transition_job, validate_job_id, BoardLock, PAUSED};
use crate::health::kill_process_tree;
use crate::json::{self, Value};

extern "C" {
    fn setpgid(pid: i32, pgid: i32) -> i32;
}

fn ensure_worktree(repo: &Path, job_id: &str) -> Result<PathBuf, String> {
    let _lock = BoardLock::acquire(repo)?;
    let wt = repo.join(".reins").join("jobs").join(job_id);
    if wt.is_dir() {
        return Ok(wt);
    }
    let branch = format!("job/{job_id}");
    let branch_exists = safe_git(repo, &["rev-parse", "--verify", &format!("refs/heads/{branch}")])?
        .status
        .success();
    let res = if branch_exists {
        safe_git(repo, &["worktree", "add", "-q", wt.to_str().ok_or("bad wt path")?, &branch])?
    } else {
        safe_git(
            repo,
            &["worktree", "add", "-q", wt.to_str().ok_or("bad wt path")?, "-b", &branch],
        )?
    };
    if !res.status.success() {
        return Err(format!(
            "worktree add {job_id}: {}",
            String::from_utf8_lossy(&res.stderr)
        ));
    }
    Ok(wt)
}

pub fn dispatch(repo: &Path, max_workers: usize, tool: Option<&str>) -> Result<Value, String> {
    dispatch_job(repo, max_workers, tool, None)
}

/// Like `dispatch`, but with `only_job` set, only that job is claimed and built.
pub fn dispatch_job(repo: &Path, max_workers: usize, tool: Option<&str>, only_job: Option<&str>) -> Result<Value, String> {
    let workers = max_workers.max(1);
    let results = Arc::new(Mutex::new(Vec::<String>::new()));
    let parked = Arc::new(Mutex::new(Vec::<String>::new()));
    let paused = Arc::new(Mutex::new(Vec::<String>::new()));
    let mut handles = Vec::with_capacity(workers);

    for idx in 0..workers {
        let repo_p = repo.to_path_buf();
        let tool_s = tool.map(str::to_string);
        let only_s = only_job.map(str::to_string);
        let res_vec = Arc::clone(&results);
        let park_vec = Arc::clone(&parked);
        let pause_vec = Arc::clone(&paused);
        let h = thread::spawn(move || loop {
            let owner = format!("dispatcher-{}-{}", std::process::id(), idx);
            let Ok(claimed) = claim_job(&repo_p, &owner, only_s.as_deref()) else {
                break;
            };
            let Some(job_id) = claimed.get("job").and_then(|v| v.as_str()).map(str::to_string) else {
                break;
            };
            let Ok(wt) = ensure_worktree(&repo_p, &job_id) else {
                let _ = transition_job(&repo_p, &job_id, "parked", None, Some("worktree setup failed"));
                park_vec.lock().expect("lock").push(job_id);
                continue;
            };
            let run_job = crate::captain::trusted_script_or_unrunnable(&["autopilot", "run-job"]);
            let mut cmd = Command::new(&run_job);
            cmd.env("REINS_MAIN", &repo_p)
                .arg("--repo")
                .arg(&repo_p)
                .arg("--allow-main-advance");
            if let Some(v) = crate::captain::hands_on_for_token_login(&repo_p) {
                cmd.env("REINS_HANDS_ON", v);
            }
            if let Some(ref t) = tool_s {
                cmd.args(["--tool", t]);
            }
            cmd.arg(&job_id);
            unsafe {
                cmd.pre_exec(|| {
                    let _ = setpgid(0, 0);
                    Ok(())
                });
            }
            let run_out = cmd.output();
            match run_out {
                Ok(out) if out.status.success() => {
                    let head_sha = safe_git(&wt, &["rev-parse", "HEAD"])
                        .ok()
                        .filter(|o| o.status.success())
                        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                        .unwrap_or_default();
                    let _ = transition_job(&repo_p, &job_id, "verified", Some(&head_sha), None);
                    res_vec.lock().expect("lock").push(job_id);
                }
                Ok(out) if out.status.code() == Some(EXIT_PAUSED) => {
                    let note = pause_note(&String::from_utf8_lossy(&out.stderr));
                    let _ = transition_job(&repo_p, &job_id, PAUSED, None, Some(&note));
                    pause_vec.lock().expect("lock").push(job_id);
                }
                _ => {
                    record_early_stop(&repo_p, &job_id);
                    let _ = transition_job(&repo_p, &job_id, "parked", None, Some("run-job failed"));
                    park_vec.lock().expect("lock").push(job_id);
                }
            }
        });
        handles.push(h);
    }

    for h in handles {
        let _ = h.join();
    }

    let mut out = BTreeMap::new();
    out.insert(
        "verified".to_string(),
        Value::Array(results.lock().expect("lock").iter().cloned().map(Value::Str).collect()),
    );
    out.insert(
        "parked".to_string(),
        Value::Array(parked.lock().expect("lock").iter().cloned().map(Value::Str).collect()),
    );
    out.insert(
        PAUSED.to_string(),
        Value::Array(paused.lock().expect("lock").iter().cloned().map(Value::Str).collect()),
    );
    Ok(Value::Object(out))
}

pub const EXIT_PAUSED: i32 = 75;
const PAUSE_PREFIX: &str = "run-job: paused";

pub fn pause_note(stderr: &str) -> String {
    stderr
        .lines()
        .rev()
        .find_map(|l| l.trim().strip_prefix(PAUSE_PREFIX))
        .map(|rest| format!("paused{}", rest.chars().take(160).collect::<String>()))
        .unwrap_or_else(|| "paused at the usage limit".to_string())
}

struct TryWin {
    try_id: usize,
    commit: String,
    tokens: i64,
}

fn parse_try_line(stdout: &str) -> (Option<String>, i64) {
    for line in stdout.lines().rev() {
        if line.contains("autopilot try verified") {
            let mut commit = None;
            let mut tokens = 0i64;
            for tok in line.split_whitespace() {
                if let Some(c) = tok.strip_prefix("commit=") {
                    commit = Some(c.to_string());
                } else if let Some(t) = tok.strip_prefix("tokens=") {
                    tokens = t.parse().unwrap_or(0);
                }
            }
            return (commit, tokens);
        }
    }
    (None, 0)
}

fn cleanup_try_worktrees(repo: &Path, job_id: &str, count: usize) {
    let _lock = BoardLock::acquire(repo);
    for k in 1..=count {
        let wt = repo.join(".reins").join("jobs").join(format!("{job_id}-try-{k}"));
        let br = format!("job/{job_id}-try-{k}");
        if wt.exists() {
            let _ = safe_git(
                repo,
                &["worktree", "remove", "--force", wt.to_str().unwrap_or("")],
            );
            let _ = fs::remove_dir_all(&wt);
        }
        let _ = safe_git(repo, &["branch", "-D", &br]);
    }
}

pub fn race(repo: &Path, job_id: &str, tries: usize, tool: Option<&str>) -> Result<Value, String> {
    validate_job_id(job_id)?;
    let state_path = repo.join(".reins").join("state").join(format!("{job_id}.json"));
    let state_text = fs::read_to_string(&state_path)
        .map_err(|_| format!("race refused: no active state for '{job_id}' (run round 0 normally first)"))?;
    let state_val = json::parse(&state_text)?;
    let rounds = state_val.get("rounds").and_then(|v| v.as_i64()).unwrap_or(0);
    if rounds < 1 {
        return Err(format!("race refused: job '{job_id}' has rounds={rounds} (retry racing requires rounds >= 1)"));
    }
    if state_val.get("status").and_then(|v| v.as_str()) != Some("active") {
        return Err(format!("race refused: job '{job_id}' status is not active"));
    }

    let stop_check = crate::captain::trusted_script_or_unrunnable(&["gates", "stop-check"]);
    let plan_path = repo.join("plans").join(job_id).join("plan.md");
    let sc = Command::new(&stop_check)
        .env("REINS_MAIN", repo)
        .arg(job_id)
        .arg("--plan")
        .arg(&plan_path)
        .output()
        .map_err(|e| format!("stop-check: {e}"))?;
    if !sc.status.success() {
        return Err(String::from_utf8_lossy(&sc.stdout).trim().to_string());
    }

    let count = tries.clamp(1, 3);
    let main_wt = ensure_worktree(repo, job_id)?;
    let base_sha = String::from_utf8_lossy(
        &safe_git(&main_wt, &["rev-parse", "HEAD"])?.stdout,
    )
    .trim()
    .to_string();

    cleanup_try_worktrees(repo, job_id, 3);
    {
        let _lock = BoardLock::acquire(repo)?;
        for k in 1..=count {
            let wt = repo.join(".reins").join("jobs").join(format!("{job_id}-try-{k}"));
            let br = format!("job/{job_id}-try-{k}");
            let add = safe_git(
                repo,
                &[
                    "worktree",
                    "add",
                    "-q",
                    "-b",
                    &br,
                    wt.to_str().ok_or("bad try wt")?,
                    &base_sha,
                ],
            )?;
            if !add.status.success() {
                drop(_lock);
                cleanup_try_worktrees(repo, job_id, k);
                return Err(format!(
                    "create try worktree {k}: {}",
                    String::from_utf8_lossy(&add.stderr)
                ));
            }
        }
    }

    let won = Arc::new(AtomicBool::new(false));
    let winner: Arc<Mutex<Option<TryWin>>> = Arc::new(Mutex::new(None));
    let child_pids = Arc::new(Mutex::new(Vec::<u32>::new()));
    let mut handles = Vec::with_capacity(count);

    for k in 1..=count {
        let repo_p = repo.to_path_buf();
        let job_s = job_id.to_string();
        let tool_s = tool.map(str::to_string);
        let won_c = Arc::clone(&won);
        let win_c = Arc::clone(&winner);
        let pids_c = Arc::clone(&child_pids);
        let h = thread::spawn(move || {
            let wt = repo_p.join(".reins").join("jobs").join(format!("{job_s}-try-{k}"));
            let br = format!("job/{job_s}-try-{k}");
            let run_job = crate::captain::trusted_script_or_unrunnable(&["autopilot", "run-job"]);
            let mut cmd = Command::new(&run_job);
            cmd.env("REINS_MAIN", &repo_p)
                .args([
                    "--repo",
                    repo_p.to_str().unwrap_or("."),
                    "--worktree",
                    wt.to_str().unwrap_or("."),
                    "--branch",
                    &br,
                    "--try-id",
                    &k.to_string(),
                    "--allow-main-advance",
                ]);
            if let Some(ref t) = tool_s {
                cmd.args(["--tool", t]);
            }
            cmd.arg(&job_s).stdout(Stdio::piped()).stderr(Stdio::piped());
            unsafe {
                cmd.pre_exec(|| {
                    let _ = setpgid(0, 0);
                    Ok(())
                });
            }

            if won_c.load(Ordering::SeqCst) {
                return;
            }
            let Ok(child) = cmd.spawn() else {
                return;
            };
            let pid = child.id();
            pids_c.lock().expect("lock").push(pid);
            if won_c.load(Ordering::SeqCst) {
                kill_process_tree(pid as i64);
                return;
            }
            let Ok(out) = child.wait_with_output() else {
                return;
            };
            if out.status.success() && !won_c.swap(true, Ordering::SeqCst) {
                let stdout = String::from_utf8_lossy(&out.stdout);
                let (parsed_sha, tokens) = parse_try_line(&stdout);
                let commit = parsed_sha.unwrap_or_else(|| {
                    safe_git(&wt, &["rev-parse", "HEAD"])
                        .ok()
                        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                        .unwrap_or_default()
                });
                *win_c.lock().expect("lock") = Some(TryWin {
                    try_id: k,
                    commit,
                    tokens,
                });
                let to_kill: Vec<u32> = pids_c
                    .lock()
                    .expect("lock")
                    .iter()
                    .copied()
                    .filter(|&other_pid| other_pid != pid)
                    .collect();
                for other_pid in to_kill {
                    kill_process_tree(other_pid as i64);
                }
            }
        });
        handles.push(h);
    }

    for h in handles {
        let _ = h.join();
    }

    let win = winner.lock().expect("lock").take();
    if let Some(ref w) = win {
        let reset = safe_git(&main_wt, &["reset", "--hard", &w.commit])?;
        if !reset.status.success() {
            cleanup_try_worktrees(repo, job_id, count);
    let _ = fs::remove_dir_all(repo.join(".reins").join("runtime").join(job_id).join("tries"));
            return Err("failed to fast-forward winning try commit".to_string());
        }
        let try_rt = repo
            .join(".reins")
            .join("runtime")
            .join(job_id)
            .join("tries")
            .join(w.try_id.to_string());
        if try_rt.join("report.md").is_file() {
            let _ = fs::copy(try_rt.join("report.md"), repo.join("plans").join(job_id).join("report.md"));
        }
        let reviews_dir = repo.join("reviews");
        let _ = fs::create_dir_all(&reviews_dir);
        if try_rt.join("review.md").is_file() {
            let _ = fs::copy(try_rt.join("review.md"), reviews_dir.join(format!("{job_id}.md")));
        }
        if try_rt.join("review.rounds").is_file() {
            let _ = fs::copy(try_rt.join("review.rounds"), reviews_dir.join(format!("{job_id}.rounds")));
        }

        let job_state = crate::captain::trusted_script_or_unrunnable(&["gates", "job-state"]);
        let _ = Command::new(&job_state)
            .env("REINS_MAIN", repo)
            .args(["round", job_id, "--tokens", &w.tokens.to_string()])
            .output();
        let ver = Command::new(&job_state)
            .env("REINS_MAIN", repo)
            .args(["verified", job_id])
            .output()
            .map_err(|e| format!("job-state verified: {e}"))?;
        if !ver.status.success() {
            cleanup_try_worktrees(repo, job_id, count);
    let _ = fs::remove_dir_all(repo.join(".reins").join("runtime").join(job_id).join("tries"));
            return Err(format!(
                "job-state verified failed: {}",
                String::from_utf8_lossy(&ver.stderr)
            ));
        }
        let _ = transition_job(repo, job_id, "verified", Some(&w.commit), None);
    } else {
        let job_state = crate::captain::trusted_script_or_unrunnable(&["gates", "job-state"]);
        let _ = Command::new(&job_state)
            .env("REINS_MAIN", repo)
            .args(["round", job_id, "--tokens", "0"])
            .output();
    }

    cleanup_try_worktrees(repo, job_id, count);
    let _ = fs::remove_dir_all(repo.join(".reins").join("runtime").join(job_id).join("tries"));

    match win {
        Some(w) => {
            let mut out = BTreeMap::new();
            out.insert("job".to_string(), Value::Str(job_id.to_string()));
            out.insert("winner_try".to_string(), Value::Int(w.try_id as i64));
            out.insert("commit".to_string(), Value::Str(w.commit));
            Ok(Value::Object(out))
        }
        None => Err(format!("all {count} race tries failed for '{job_id}'")),
    }
}

/// run-job stops before `job-state init` leave no state file. A parked job with none must not look retryable, so it is written down as sign 3. An existing file is never touched.
fn record_early_stop(repo: &Path, job_id: &str) {
    let dir = repo.join(".reins").join("state");
    let file = dir.join(format!("{job_id}.json"));
    if fs::symlink_metadata(&file).is_ok() || fs::create_dir_all(&dir).is_err() {
        return;
    }
    let mut map = BTreeMap::new();
    map.insert("job".to_string(), Value::Str(job_id.to_string()));
    map.insert("status".to_string(), Value::Str("stopped (sign 3)".to_string()));
    map.insert("stop_kind".to_string(), Value::Int(3));
    map.insert("humans_only".to_string(), Value::Bool(false));
    map.insert("reason".to_string(), Value::Str("run-job failed before the job state was started".to_string()));
    let _ = fs::write(&file, Value::Object(map).to_pretty_string());
}

#[cfg(test)]
mod tests {
    use super::{dispatch_job, pause_note, record_early_stop};
    use crate::board::{add_job, init_board, load_board};
    use std::process::Command;

    #[test]
    fn dispatching_one_job_leaves_the_other_ready_jobs_alone() {
        let dir = std::env::temp_dir().join(format!("reins-dispatch-one-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        for args in [
            vec!["init", "-q", "-b", "main"],
            vec!["-c", "user.email=t@example.com", "-c", "user.name=T", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "base"],
        ] {
            assert!(Command::new("git").arg("-C").arg(&dir).args(&args).status().unwrap().success());
        }
        init_board(&dir).unwrap();
        add_job(&dir, "one-a", Some("low"), vec!["a.txt".into()], vec![], false, false).unwrap();
        add_job(&dir, "one-b", Some("low"), vec!["b.txt".into()], vec![], false, false).unwrap();
        for id in ["one-a", "one-b"] {
            crate::board::transition_job(&dir, id, "ready", None, None).unwrap();
        }
        dispatch_job(&dir, 1, None, Some("one-b")).unwrap();
        let board = load_board(&dir).unwrap();
        assert_eq!(board.find("one-a").unwrap().status, "ready");
        assert_ne!(board.find("one-b").unwrap().status, "ready");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn dispatch_hands_the_saved_human_flag_to_run_job_only() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("reins-dispatch-hands-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let skills = root.join("shop").join(".agents").join("skills").join("autopilot");
        std::fs::create_dir_all(&skills).unwrap();
        let run_job = skills.join("run-job");
        std::fs::write(&run_job, "#!/bin/sh\nprintf '%s' \"${REINS_HANDS_ON-unset}\" > \"$REINS_MAIN/hands.out\"\nprintenv > \"$REINS_MAIN/env.out\"\nexit 0\n").unwrap();
        std::fs::set_permissions(&run_job, std::fs::Permissions::from_mode(0o755)).unwrap();
        let dir = root.join("proj");
        std::fs::create_dir_all(dir.join(".reins")).unwrap();
        for args in [
            vec!["init", "-q", "-b", "main"],
            vec!["-c", "user.email=t@example.com", "-c", "user.name=T", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "base"],
        ] {
            assert!(Command::new("git").arg("-C").arg(&dir).args(&args).status().unwrap().success());
        }
        std::fs::write(dir.join(".reins").join("settings.json"), "{\"autopilot\": {\"claude_login\": \"token\"}}").unwrap();
        init_board(&dir).unwrap();
        add_job(&dir, "hands-a", Some("low"), vec!["a.txt".into()], vec![], false, false).unwrap();
        crate::board::transition_job(&dir, "hands-a", "ready", None, None).unwrap();
        crate::captain::set_trusted(&root.join("shop"));
        std::env::set_var("REINS_HANDS_ON", "1");
        crate::captain::take_hands_on();
        assert!(std::env::var_os("REINS_HANDS_ON").is_none());
        dispatch_job(&dir, 1, Some("claude"), Some("hands-a")).unwrap();
        assert_eq!(std::fs::read_to_string(dir.join("hands.out")).unwrap(), "1");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn a_failed_run_with_no_state_file_is_recorded_as_sign_3() {
        let root = std::env::temp_dir().join(format!("reins-early3-{}", std::process::id()));
        let state = root.join(".reins").join("state");
        std::fs::create_dir_all(&state).unwrap();
        record_early_stop(&root, "early");
        let text = std::fs::read_to_string(state.join("early.json")).unwrap();
        assert!(text.contains("\"stop_kind\": 3") && text.contains("sign 3"), "{text}");
        std::fs::write(state.join("kept.json"), "{\"stop_kind\": 2}").unwrap();
        record_early_stop(&root, "kept");
        assert_eq!(std::fs::read_to_string(state.join("kept.json")).unwrap(), "{\"stop_kind\": 2}");
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn pause_note_uses_run_jobs_last_pause_line() {
        let err = "warning: x\nrun-job: paused at the usage limit until 2026-12-11 05:05 JST\n";
        assert_eq!(pause_note(err), "paused at the usage limit until 2026-12-11 05:05 JST");
        assert_eq!(pause_note("boom"), "paused at the usage limit");
    }
}
