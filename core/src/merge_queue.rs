use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

use crate::board::{
    job_areas_overlap, load_board, load_speeds, now_epoch, parse_risk, read_locked_risk, safe_git,
    save_board, save_speeds, validate_job_id, BoardLock, Job,
};
use crate::json::{self, Value};

static WORK_SEQ: AtomicUsize = AtomicUsize::new(0);

fn risk_rank(r: &str) -> u8 {
    match r {
        "high" => 3,
        "medium" => 2,
        _ => 1,
    }
}

fn max_risk(a: &str, b: &str) -> String {
    if risk_rank(a) >= risk_rank(b) {
        a.to_string()
    } else {
        b.to_string()
    }
}

fn git_rev(dir: &Path, rev: &str) -> Result<String, String> {
    let out = safe_git(dir, &["rev-parse", "--verify", rev])?;
    if !out.status.success() {
        return Err(format!(
            "git rev-parse {rev} failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

fn temp_dir(prefix: &str) -> Result<PathBuf, String> {
    let seq = WORK_SEQ.fetch_add(1, Ordering::Relaxed);
    let p = std::env::temp_dir().join(format!("{prefix}-{}-{seq}", std::process::id()));
    if p.exists() {
        let _ = fs::remove_dir_all(&p);
    }
    fs::create_dir_all(&p).map_err(|e| format!("create temp dir {}: {e}", p.display()))?;
    Ok(p)
}

pub(crate) fn is_safety_path(path: &str) -> bool {
    let p = path.trim();
    p.starts_with("checks/")
        || p.starts_with("tripwires/")
        || p.starts_with(".claude/settings")
        || p == ".agents/hooks.json"
        || p == ".cursor/hooks.json"
        || p == ".codex/hooks.json"
        || p == ".opencode/plugins/reins-tripwires.ts"
}

fn review_tally_passed(repo: &Path, job: &str, commit_hash: &str) -> bool {
    let p = repo.join("reviews").join(format!("{job}.rounds"));
    let Ok(text) = fs::read_to_string(&p) else {
        return false;
    };
    let last_pass = text
        .lines()
        .rev()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(|l| l == "pass")
        .unwrap_or(false);
    if !last_pass {
        return false;
    }
    let Ok(meta) = fs::metadata(&p) else {
        return false;
    };
    let Ok(modified) = meta.modified() else {
        return false;
    };
    let Ok(mtime_dur) = modified.duration_since(std::time::UNIX_EPOCH) else {
        return false;
    };
    let Ok(ct_out) = safe_git(repo, &["show", "-s", "--format=%ct", commit_hash]) else {
        return false;
    };
    if !ct_out.status.success() {
        return false;
    }
    let Ok(commit_ts) = String::from_utf8_lossy(&ct_out.stdout).trim().parse::<u64>() else {
        return false;
    };
    mtime_dur.as_secs() >= commit_ts
}

fn lock_verified_for_speed2(repo: &Path, job_id: &str) -> bool {
    let lock_p = repo.join(".reins").join("locks").join(format!("{job_id}.json"));
    let Ok(text) = fs::read_to_string(&lock_p) else {
        return false;
    };
    let Ok(val) = json::parse(&text) else {
        return false;
    };
    if val
        .get("risk")
        .and_then(|v| v.as_str())
        .map(str::is_empty)
        .unwrap_or(true)
    {
        return false;
    }
    let Ok(lock_job) = crate::captain::trusted_script(&["gates", "lock-job"]) else {
        return false;
    };
    let plan_path = repo.join("plans").join(job_id).join("plan.md");
    if plan_path.is_file() {
        return run_lock_verify(repo, &lock_job, job_id, &plan_path, SUBPROCESS_SECONDS);
    }
    true
}

/// Every subprocess a merge guard runs gets a time limit, so a page read can never hang on one.
const SUBPROCESS_SECONDS: u64 = 15;

fn run_lock_verify(repo: &Path, lock_job: &Path, job_id: &str, plan_path: &Path, seconds: u64) -> bool {
    let mut cmd = Command::new(lock_job);
    cmd.env("REINS_MAIN", repo).args([
        "--job",
        job_id,
        "--repo",
        repo.to_str().unwrap_or("."),
        "--verify",
        plan_path.to_str().unwrap_or("."),
    ]);
    matches!(crate::app_api::run_command_with_timeout(&mut cmd, seconds), Ok((0, _)))
}

fn rerated_risk(repo: &Path, job: &Job, target_head: &str) -> String {
    let diff_out = match safe_git(repo, &["diff", target_head, &job.commit_hash]) {
        Ok(o) if o.status.success() => o.stdout,
        _ => return "high".to_string(),
    };
    let Ok(td) = temp_dir("reins-rsize") else {
        return "high".to_string();
    };
    let diff_file = td.join("change.diff");
    if fs::write(&diff_file, &diff_out).is_err() {
        let _ = fs::remove_dir_all(&td);
        return "high".to_string();
    }
    let plan = repo.join("plans").join(&job.id).join("plan.md");
    let Ok(rsize_bin) = crate::captain::trusted_script(&["reviewer", "review-size"]) else {
        let _ = fs::remove_dir_all(&td);
        return "high".to_string();
    };
    let out = Command::new(&rsize_bin).arg(&plan).arg(&diff_file).output();
    let _ = fs::remove_dir_all(&td);
    let Ok(res) = out else {
        return "high".to_string();
    };
    if !res.status.success() {
        return "high".to_string();
    }
    let stdout = String::from_utf8_lossy(&res.stdout);
    let first = stdout.lines().next().unwrap_or("").trim();
    if first.starts_with("skip:") {
        return max_risk(&job.locked_risk, &job.risk);
    }
    parse_risk(first).unwrap_or_else(|| "high".to_string())
}

fn touches_safety_paths(repo: &Path, target_head: &str, commit: &str) -> bool {
    let Ok(out) = safe_git(
        repo,
        &["diff", "--name-only", "--no-renames", "-z", target_head, commit],
    ) else {
        return true;
    };
    if !out.status.success() {
        return true;
    }
    out.stdout
        .split(|b| *b == 0)
        .filter(|s| !s.is_empty())
        .any(|raw| is_safety_path(&String::from_utf8_lossy(raw)))
}

fn run_batch_checks(repo: &Path, wt: &Path, base_sha: &str, batch: &[Job]) -> Result<(), String> {
    let sandbox = crate::captain::trusted_script(&["autopilot", "sandbox"])?;
    if !wt.join("checks").join("run").is_file() {
        return Err("missing checks/run in batch worktree".to_string());
    }
    let mut run_cmd = Command::new(&sandbox);
    run_cmd.env("REINS_MAIN", repo).arg("--check").arg(wt).arg("./checks/run");
    let res = run_cmd.output().map_err(|e| format!("sandbox checks/run: {e}"))?;
    if !res.status.success() {
        return Err(format!(
            "checks/run failed: {}",
            String::from_utf8_lossy(&res.stdout)
        ));
    }
    let mut done_set = BTreeSet::new();
    for job in batch {
        let lock_p = repo.join(".reins").join("locks").join(format!("{}.json", job.id));
        if let Ok(text) = fs::read_to_string(lock_p) {
            if let Ok(val) = json::parse(&text) {
                if let Some(done_checks) = val.get("done_checks").and_then(|x| x.as_object()) {
                    for rel in done_checks.keys() {
                        done_set.insert(rel.clone());
                    }
                }
            }
        }
    }
    for rel in done_set {
        let res = Command::new(&sandbox)
            .env("REINS_MAIN", repo)
            .arg("--check")
            .arg(wt)
            .arg("bash")
            .arg(&rel)
            .output()
            .map_err(|e| format!("sandbox {rel}: {e}"))?;
        if !res.status.success() {
            return Err(format!("locked done check {rel} failed"));
        }
    }
    let secret_scan = crate::captain::trusted_script(&["secrets", "secret-scan"])?;
    let cfg = crate::captain::trusted_script(&["reviewer", "gitleaks.toml"])?;
    let res = Command::new("python3")
        .env("REINS_MAIN", repo)
        .arg(&secret_scan)
        .arg("--repo")
        .arg(wt)
        .arg("--config")
        .arg(&cfg)
        .arg("--range")
        .arg(format!("{base_sha}..HEAD"))
        .output()
        .map_err(|e| format!("secret-scan: {e}"))?;
    if !res.status.success() {
        return Err("secret or canary detected in batch".to_string());
    }
    Ok(())
}

fn test_batch(
    repo: &Path,
    target_branch: &str,
    jobs: &[Job],
    passed: &mut Vec<String>,
    failed: &mut Vec<String>,
    deferred: &mut Vec<Job>,
) -> Result<(), String> {
    if jobs.is_empty() {
        return Ok(());
    }
    let wt = temp_dir("reins-mq-wt")?;
    let add_out = safe_git(
        repo,
        &[
            "worktree",
            "add",
            "--detach",
            wt.to_str().ok_or("non-utf8 wt")?,
            target_branch,
        ],
    )?;
    if !add_out.status.success() {
        let _ = fs::remove_dir_all(&wt);
        return Err(format!(
            "worktree add failed: {}",
            String::from_utf8_lossy(&add_out.stderr)
        ));
    }

    let base_out = safe_git(&wt, &["rev-parse", "HEAD"])?;
    if !base_out.status.success() {
        let _ = safe_git(repo, &["worktree", "remove", "--force", wt.to_str().unwrap_or("")]);
        let _ = fs::remove_dir_all(&wt);
        return Err("rev-parse HEAD in merge-queue worktree failed".to_string());
    }
    let base_sha = String::from_utf8_lossy(&base_out.stdout).trim().to_string();

    let mut assembled = Vec::new();
    for job in jobs {
        let m_out = safe_git(&wt, &["merge", "--no-ff", "--no-edit", &job.commit_hash])?;
        if m_out.status.success() {
            assembled.push(job.clone());
        } else {
            let _ = safe_git(&wt, &["merge", "--abort"]);
            if jobs.len() == 1 {
                failed.push(job.id.clone());
            } else {
                deferred.push(job.clone());
            }
        }
    }

    let check_res = if assembled.is_empty() {
        Ok(())
    } else {
        run_batch_checks(repo, &wt, &base_sha, &assembled)
    };
    let _ = safe_git(
        repo,
        &["worktree", "remove", "--force", wt.to_str().unwrap_or("")],
    );
    let _ = fs::remove_dir_all(&wt);

    if assembled.is_empty() {
        return Ok(());
    }
    if check_res.is_ok() {
        for j in assembled {
            passed.push(j.id);
        }
        return Ok(());
    }
    if assembled.len() == 1 {
        failed.push(assembled[0].id.clone());
        return Ok(());
    }
    let mid = assembled.len() / 2;
    let (left, right) = assembled.split_at(mid);
    test_batch(repo, target_branch, left, passed, failed, deferred)?;
    test_batch(repo, target_branch, right, passed, failed, deferred)?;
    Ok(())
}

pub fn enqueue_job(
    repo: &Path,
    job_id: &str,
    commit: &str,
    base: Option<&str>,
    manual: bool,
    second_yes: bool,
) -> Result<Job, String> {
    validate_job_id(job_id)?;
    let _lock = BoardLock::acquire(repo)?;
    enqueue_job_held(repo, job_id, commit, base, manual, second_yes)
}

/// The body of `enqueue_job`. The caller holds the board lock.
fn enqueue_job_held(
    repo: &Path,
    job_id: &str,
    commit: &str,
    base: Option<&str>,
    manual: bool,
    second_yes: bool,
) -> Result<Job, String> {
    let resolved_commit = git_rev(repo, &format!("{commit}^{{commit}}"))?;
    let mut board = load_board(repo)?;
    let target_areas = board
        .find(job_id)
        .ok_or_else(|| format!("job '{job_id}' not found on board"))?
        .areas
        .clone();
    for other in &board.jobs {
        if other.id != job_id
            && matches!(
                other.status.as_str(),
                "claimed" | "building" | "checking" | "review" | "merge_queue"
            )
            && job_areas_overlap(&target_areas, &other.areas)
        {
            return Err(format!(
                "cannot enqueue '{job_id}': areas overlap with active/queued job '{}'",
                other.id
            ));
        }
    }
    let job = board
        .find_mut(job_id)
        .ok_or_else(|| format!("job '{job_id}' not found on board"))?;
    if job.status == "done" {
        return Err(format!("job '{job_id}' is already merged, so the queue will not take it"));
    }
    if job.status != "verified" {
        return Err(format!("job '{job_id}' is {}, not verified, so the queue will not take it", job.status));
    }
    let main_branch = project_main_branch(repo);
    let in_main = safe_git(repo, &["merge-base", "--is-ancestor", &resolved_commit, &format!("refs/heads/{main_branch}")])
        .map(|o| o.status.success())
        .unwrap_or(false);
    if in_main {
        return Err(format!("cannot enqueue '{job_id}': the commit is already in {main_branch}, so there is nothing to merge"));
    }
    job.commit_hash = resolved_commit;
    if let Some(b) = base {
        job.base_hash = b.to_string();
    }
    if manual {
        job.manual = true;
    }
    if second_yes {
        job.second_yes_checks = true;
    }
    let fallback_risk = job.risk.clone();
    job.locked_risk = read_locked_risk(repo, job_id, &fallback_risk);
    job.status = "merge_queue".to_string();
    job.owner = None;
    job.updated_at = now_epoch();
    let updated = job.clone();
    save_board(repo, &board)?;
    Ok(updated)
}

/// The Enqueue route: puts a verified job in the merge queue. It runs the same guard as the Merge button
/// (verified commit, plan lock, passing review, approvers) and then `enqueue_job`, which re-checks `verified` under the board lock.
pub fn enqueue_verified(repo: &Path, job_id: &str) -> Result<Job, (u16, String)> {
    validate_job_id(job_id).map_err(|e| (400, e))?;
    let _lock = BoardLock::acquire(repo).map_err(|e| (500, e))?;
    let board = load_board(repo).map_err(|e| (500, e))?;
    let job = board
        .find(job_id)
        .ok_or_else(|| (404, format!("job '{job_id}' not found on board")))?;
    merge_guard(repo, job).map_err(|e| (409, e))?;
    enqueue_job_held(repo, job_id, &job.commit_hash, None, job.manual, job.second_yes_checks).map_err(|e| (409, e))
}

pub fn github_on(repo: &Path) -> bool {
    let Ok(meta) = fs::metadata(repo.join(".reins").join("settings.json")) else {
        return false;
    };
    if meta.len() > 1_000_000 {
        return false;
    }
    let Ok(text) = fs::read_to_string(repo.join(".reins").join("settings.json")) else {
        return false;
    };
    let Ok(val) = json::parse(&text) else {
        return false;
    };
    val.get("hands")
        .and_then(|h| h.get("github"))
        .and_then(|g| g.get("on"))
        .and_then(|v| v.as_bool())
        == Some(true)
}

pub fn github_pr_script() -> Result<PathBuf, String> {
    crate::captain::trusted_script(&["hands", "github-pr"])
}

fn approvers_allow_merge(repo: &Path, job_id: &str, risk: &str, commit: &str) -> bool {
    if !github_on(repo) {
        return true;
    }
    let Ok(script) = github_pr_script() else {
        return false;
    };
    run_approvers_script(repo, &script, job_id, risk, commit, SUBPROCESS_SECONDS)
}

/// Asks GitHub (through the script) whether the approvers said yes. A slow answer counts as "not yet".
fn run_approvers_script(repo: &Path, script: &Path, job_id: &str, risk: &str, commit: &str, seconds: u64) -> bool {
    let mut cmd = Command::new("python3");
    crate::captain::clean_env(&mut cmd)
        .arg("-I")
        .arg(script)
        .arg("--repo")
        .arg(repo)
        .args(["approved", "--job", job_id, "--risk", risk, "--commit", commit]);
    matches!(crate::app_api::run_command_with_timeout(&mut cmd, seconds), Ok((0, _)))
}

pub fn run_merge_queue(repo: &Path, target_branch: &str) -> Result<Value, String> {
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    let speeds = load_speeds(repo)?;

    let queue: Vec<Job> = board
        .jobs
        .iter()
        .filter(|j| j.status == "merge_queue" && !j.commit_hash.is_empty())
        .cloned()
        .collect();

    let mut passed_ids = Vec::new();
    let mut failed_ids = Vec::new();
    let mut pending = queue;
    while !pending.is_empty() {
        let mut batch: Vec<Job> = Vec::new();
        let mut overflow: Vec<Job> = Vec::new();
        for candidate in pending {
            if batch.iter().any(|b| job_areas_overlap(&b.areas, &candidate.areas)) {
                overflow.push(candidate);
            } else {
                batch.push(candidate);
            }
        }
        let mut deferred = Vec::new();
        test_batch(repo, target_branch, &batch, &mut passed_ids, &mut failed_ids, &mut deferred)?;
        if deferred.len() == batch.len() {
            for j in deferred {
                failed_ids.push(j.id);
            }
            pending = overflow;
        } else {
            deferred.extend(overflow);
            pending = deferred;
        }
    }

    for fid in &failed_ids {
        if let Some(job) = board.find_mut(fid) {
            job.status = "parked".to_string();
            job.owner = None;
            job.note = "merge queue check or conflict failure".to_string();
            job.updated_at = now_epoch();
        }
    }

    let mut merged_ids = Vec::new();
    let mut verified_ids = Vec::new();
    let mut waiting_ids: Vec<String> = Vec::new();
    let mut merged_count = 0usize;

    for pid in &passed_ids {
        let Some(job_snapshot) = board.find(pid).cloned() else {
            continue;
        };
        let target_head = git_rev(repo, target_branch)?;
        let rerated = rerated_risk(repo, &job_snapshot, &target_head);
        let eff_risk = max_risk(&job_snapshot.locked_risk, &rerated);
        if !approvers_allow_merge(repo, &job_snapshot.id, &eff_risk, &job_snapshot.commit_hash) {
            waiting_ids.push(pid.clone());
            continue;
        }
        let rounds_ok = review_tally_passed(repo, &job_snapshot.id, &job_snapshot.commit_hash);
        let lock_ok = lock_verified_for_speed2(repo, &job_snapshot.id);
        let safety_ok =
            job_snapshot.second_yes_checks || !touches_safety_paths(repo, &target_head, &job_snapshot.commit_hash);
        let speed2_allowed = eff_risk != "high"
            && !job_snapshot.manual
            && lock_ok
            && safety_ok
            && rounds_ok
            && speeds.get(&eff_risk).speed == 2;

        if speed2_allowed {
            if merged_count > 0 || passed_ids.len() > 1 {
                let mut re_p = Vec::new();
                let mut re_f = Vec::new();
                let mut re_d = Vec::new();
                test_batch(
                    repo,
                    target_branch,
                    std::slice::from_ref(&job_snapshot),
                    &mut re_p,
                    &mut re_f,
                    &mut re_d,
                )?;
                if re_p.is_empty() {
                    if let Some(job) = board.find_mut(pid) {
                        job.status = "parked".to_string();
                        job.owner = None;
                        job.note = "failed against updated main".to_string();
                        job.updated_at = now_epoch();
                    }
                    failed_ids.push(pid.clone());
                    continue;
                }
            }
            let cur_branch = safe_git(repo, &["branch", "--show-current"])?;
            let on_target = String::from_utf8_lossy(&cur_branch.stdout).trim() == target_branch;
            if !on_target {
                let co = safe_git(repo, &["checkout", "-q", target_branch])?;
                if !co.status.success() {
                    return Err(format!(
                        "checkout {target_branch} failed: {}",
                        String::from_utf8_lossy(&co.stderr)
                    ));
                }
            }
            let merge = safe_git(
                repo,
                &[
                    "merge",
                    "--no-ff",
                    "--no-edit",
                    "-m",
                    &format!("Auto-merge job {}", job_snapshot.id),
                    &job_snapshot.commit_hash,
                ],
            )?;
            if !merge.status.success() {
                let _ = safe_git(repo, &["merge", "--abort"]);
                if let Some(job) = board.find_mut(pid) {
                    job.status = "parked".to_string();
                    job.owner = None;
                    job.note = "merge onto target failed".to_string();
                    job.updated_at = now_epoch();
                }
                failed_ids.push(pid.clone());
                continue;
            }
            let merge_sha = git_rev(repo, target_branch)?;
            if let Some(job) = board.find_mut(pid) {
                job.status = "done".to_string();
                job.owner = None;
                job.effective_risk = eff_risk;
                job.merge_commit = merge_sha;
                job.auto_merged = true;
                job.updated_at = now_epoch();
            }
            board.promote();
            merged_count += 1;
            merged_ids.push(pid.clone());
        } else {
            if let Some(job) = board.find_mut(pid) {
                job.status = "verified".to_string();
                job.owner = None;
                job.effective_risk = eff_risk;
                job.updated_at = now_epoch();
            }
            verified_ids.push(pid.clone());
        }
    }

    save_board(repo, &board)?;
    let mut out = BTreeMap::new();
    out.insert(
        "merged".to_string(),
        Value::Array(merged_ids.into_iter().map(Value::Str).collect()),
    );
    out.insert(
        "verified".to_string(),
        Value::Array(verified_ids.into_iter().map(Value::Str).collect()),
    );
    out.insert(
        "parked".to_string(),
        Value::Array(failed_ids.into_iter().map(Value::Str).collect()),
    );
    out.insert(
        "waiting".to_string(),
        Value::Array(waiting_ids.into_iter().map(Value::Str).collect()),
    );
    Ok(Value::Object(out))
}

pub fn record_merge(
    repo: &Path,
    job_id: &str,
    merge_commit: &str,
    target_branch: &str,
) -> Result<Value, String> {
    validate_job_id(job_id)?;
    let _lock = BoardLock::acquire(repo)?;
    record_merge_held(repo, job_id, merge_commit, target_branch)
}

/// Why a job cannot be merged by the button right now, or Ok when every guard holds.
/// The caller holds the board lock.
#[cfg(test)]
static GUARD_SAW_LOCK: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

fn merge_guard(repo: &Path, job: &Job) -> Result<(), String> {
    #[cfg(test)]
    GUARD_SAW_LOCK.store(crate::board::lock_is_held(repo), Ordering::SeqCst);
    match job.status.as_str() {
        "verified" => {}
        "done" => return Err("This job is already merged.".to_string()),
        "merge_queue" => return Err("The merge queue holds this job.".to_string()),
        other => return Err(format!("The job is {other}, not verified yet.")),
    }
    if job.commit_hash.is_empty() {
        return Err("The job has no verified commit.".to_string());
    }
    let tip = git_rev(repo, &format!("job/{}", job.id)).map_err(|_| "The job's branch is missing.".to_string())?;
    if tip != job.commit_hash {
        return Err("The job changed after it was verified. Check it again.".to_string());
    }
    if !lock_verified_for_speed2(repo, &job.id) {
        return Err("The plan lock is missing or no longer matches the plan.".to_string());
    }
    if !review_tally_passed(repo, &job.id, &job.commit_hash) {
        return Err("The review has not passed for this version.".to_string());
    }
    if !approvers_allow_merge(repo, &job.id, &job.locked_risk, &job.commit_hash) {
        return Err("The approvers have not said yes yet.".to_string());
    }
    Ok(())
}

/// Says whether Merge shows for this job, and why not when it does not. Only a read.
/// For reading only: board writes are atomic, so this never waits for the board lock while a merge holds it.
pub fn merge_readiness(repo: &Path, job_id: &str) -> Result<(), String> {
    let board = load_board(repo)?;
    let job = board.find(job_id).ok_or_else(|| format!("job '{job_id}' not found on board"))?;
    let tip = git_rev(repo, &format!("job/{}", job.id)).unwrap_or_default();
    let stamp = |rel: PathBuf| {
        fs::metadata(repo.join(rel))
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    };
    let main_head = git_rev(repo, &format!("refs/heads/{}", project_main_branch(repo))).unwrap_or_default();
    let key = format!(
        "{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}",
        main_head,
        stamp(PathBuf::from("reviews").join(format!("{}.md", job.id))),
        repo.display(),
        job.id,
        job.status,
        job.commit_hash,
        tip,
        stamp(PathBuf::from("plans").join(&job.id).join("plan.md")),
        stamp(PathBuf::from(".reins").join("locks").join(format!("{}.json", job.id))),
        stamp(PathBuf::from("reviews").join(format!("{}.rounds", job.id))),
        stamp(PathBuf::from(".reins").join("settings.json")),
    );
    static CACHE: std::sync::Mutex<Vec<(String, std::time::Instant, Result<(), String>)>> = std::sync::Mutex::new(Vec::new());
    if let Ok(cache) = CACHE.lock() {
        if let Some((_, at, res)) = cache.iter().find(|(k, _, _)| *k == key) {
            if at.elapsed().as_secs() < 5 {
                return res.clone();
            }
        }
    }
    let res = merge_guard(repo, job);
    if let Ok(mut cache) = CACHE.lock() {
        cache.retain(|(k, at, _)| *k != key && at.elapsed().as_secs() < 5);
        cache.push((key, std::time::Instant::now(), res.clone()));
    }
    res
}

/// The project's main branch: origin's default if set, else `main_branch` in .reins/settings.json, else "main", else "master".
pub fn project_main_branch(repo: &Path) -> String {
    let exists = |name: &str| {
        safe_git(repo, &["rev-parse", "--verify", "-q", &format!("refs/heads/{name}")])
            .map(|o| o.status.success())
            .unwrap_or(false)
    };
    if let Ok(o) = safe_git(repo, &["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"]) {
        if o.status.success() {
            let text = String::from_utf8_lossy(&o.stdout).trim().to_string();
            if let Some(name) = text.strip_prefix("origin/").filter(|n| !n.is_empty()) {
                return name.to_string();
            }
        }
    }
    let settings = repo.join(".reins").join("settings.json");
    let small = fs::metadata(&settings).map(|m| m.len() <= 1_000_000).unwrap_or(false);
    if small {
        let named = fs::read_to_string(&settings)
            .ok()
            .and_then(|t| json::parse(&t).ok())
            .and_then(|v| v.get("main_branch").and_then(|b| b.as_str()).map(str::to_string))
            .filter(|b| !b.is_empty() && b.chars().all(|c| c.is_ascii_alphanumeric() || "._/-".contains(c)) && !b.starts_with('-'));
        if let Some(name) = named {
            return name;
        }
    }
    if exists("main") {
        "main".to_string()
    } else if exists("master") {
        "master".to_string()
    } else {
        "main".to_string()
    }
}

/// The branch the project is on, but only when it is the project's main branch.
pub fn current_main_branch(repo: &Path) -> Result<String, String> {
    let out = safe_git(repo, &["symbolic-ref", "--short", "-q", "HEAD"])?;
    let current = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if out.status.success() && current == project_main_branch(repo) {
        Ok(current)
    } else {
        Err("The project is not on its main branch".to_string())
    }
}

/// True when `git status --porcelain` output lists a change outside the notes folders.
fn code_changed(porcelain: &[u8]) -> bool {
    let notes_only = ["plans/", "research/", "reviews/", "memory/", "harness-map/"];
    String::from_utf8_lossy(porcelain)
        .lines()
        .any(|l| !notes_only.iter().any(|dir| l.get(3..).map(|p| p.trim_matches('"').starts_with(dir)).unwrap_or(false)))
}

/// The Merge button. One human click merges one verified job, holding the board lock the whole time,
/// so the queue and a second click can never merge the same job.
pub fn button_merge(repo: &Path, job_id: &str) -> Result<Value, (u16, String)> {
    validate_job_id(job_id).map_err(|e| (400, e))?;
    let _lock = BoardLock::acquire(repo).map_err(|e| (500, e))?;
    let board = load_board(repo).map_err(|e| (500, e))?;
    let job = board.find(job_id).ok_or_else(|| (404, format!("job '{job_id}' not found on board")))?.clone();
    merge_guard(repo, &job).map_err(|e| (409, e))?;
    let target_branch = current_main_branch(repo).map_err(|_| (409, "The project is not on its main branch, so nothing was merged.".to_string()))?;
    let dirty = safe_git(repo, &["status", "--porcelain", "--untracked-files=no"]).map_err(|e| (500, e))?;
    if !dirty.status.success() || code_changed(&dirty.stdout) {
        return Err((409, "The project has uncommitted changes, so nothing was merged. Save or undo them first.".to_string()));
    }
    let before = git_rev(repo, "HEAD").map_err(|e| (500, e))?;
    let merge = safe_git(
        repo,
        &["merge", "--no-ff", "--no-edit", "-m", &format!("Merge job {job_id}"), &job.commit_hash],
    )
    .map_err(|e| (500, e))?;
    if !merge.status.success() {
        let _ = safe_git(repo, &["merge", "--abort"]);
        return Err((409, "The job does not merge cleanly with main, so nothing was merged.".to_string()));
    }
    let merge_sha = git_rev(repo, "HEAD").map_err(|e| (500, e))?;
    match record_merge_held(repo, job_id, &merge_sha, &target_branch) {
        Ok(rec) => {
            let mut out = BTreeMap::new();
            out.insert("ok".to_string(), Value::Bool(true));
            out.insert("job".to_string(), Value::Str(job_id.to_string()));
            out.insert("merge_commit".to_string(), Value::Str(merge_sha));
            out.insert("record".to_string(), rec);
            Ok(Value::Object(out))
        }
        Err(e) => {
            Err((500, take_back_merge(repo, &before, &e)))
        }
    }
}

/// Moves main back to `before` after a record failure, and says plainly if git refused.
fn take_back_merge(repo: &Path, before: &str, cause: &str) -> String {
    match safe_git(repo, &["reset", "-q", "--keep", before]) {
        Ok(o) if o.status.success() => format!("The merge could not be recorded, so it was taken back: {cause}"),
        Ok(o) => format!(
            "The merge could not be recorded AND could not be taken back: git refused ({}). The merge is still in main, so run `git reset --keep {before}` by hand. Cause: {cause}",
            String::from_utf8_lossy(&o.stderr).trim()
        ),
        Err(e) => format!(
            "The merge could not be recorded AND could not be taken back ({e}). The merge is still in main, so run `git reset --keep {before}` by hand. Cause: {cause}"
        ),
    }
}

/// Writes the speeds, then the board. If the board write fails, the speeds go back to what they were, so a failed record never leaves a raised streak.
fn write_record(
    repo: &Path,
    board: &crate::board::Board,
    new_speeds: &crate::board::Speeds,
    old_speeds: &crate::board::Speeds,
    put_speeds: &dyn Fn(&Path, &crate::board::Speeds) -> Result<(), String>,
    put_board: &dyn Fn(&Path, &crate::board::Board) -> Result<(), String>,
) -> Result<(), String> {
    put_speeds(repo, new_speeds)?;
    if let Err(e) = put_board(repo, board) {
        return match put_speeds(repo, old_speeds) {
            Ok(()) => Err(e),
            Err(e2) => Err(format!("{e}; the speeds could not be put back either: {e2}")),
        };
    }
    Ok(())
}

fn record_merge_held(
    repo: &Path,
    job_id: &str,
    merge_commit: &str,
    target_branch: &str,
) -> Result<Value, String> {
    let resolved_merge = git_rev(repo, &format!("{merge_commit}^{{commit}}"))?;
    let mut board = load_board(repo)?;
    let mut speeds = load_speeds(repo)?;
    let job_snap = board
        .find(job_id)
        .ok_or_else(|| format!("job '{job_id}' not found on board"))?
        .clone();
    if job_snap.status == "done" {
        return Err(format!(
            "job '{job_id}' is already done (merge {})",
            job_snap.merge_commit
        ));
    }

    let p2_out = safe_git(repo, &["rev-parse", "--verify", &format!("{resolved_merge}^2")])?;
    let unmodified = if p2_out.status.success() {
        let p2 = String::from_utf8_lossy(&p2_out.stdout).trim().to_string();
        !job_snap.commit_hash.is_empty() && p2 == job_snap.commit_hash
    } else {
        false
    };

    let p1_out = safe_git(repo, &["rev-parse", "--verify", &format!("{resolved_merge}^1")])?;
    let target_base = if p1_out.status.success() {
        String::from_utf8_lossy(&p1_out.stdout).trim().to_string()
    } else {
        git_rev(repo, target_branch)?
    };
    let eff_risk = if !job_snap.effective_risk.is_empty() {
        job_snap.effective_risk.clone()
    } else if !job_snap.commit_hash.is_empty() {
        max_risk(&job_snap.locked_risk, &rerated_risk(repo, &job_snap, &target_base))
    } else {
        job_snap.locked_risk.clone()
    };

    let old_speeds = speeds.clone();
    if unmodified {
        speeds.record_clean(&eff_risk);
    } else {
        speeds.reset_streak(&eff_risk);
    }

    if let Some(job) = board.find_mut(job_id) {
        job.status = "done".to_string();
        job.owner = None;
        job.merge_commit = resolved_merge;
        job.effective_risk = eff_risk.clone();
        job.updated_at = now_epoch();
    }
    board.promote();
    write_record(repo, &board, &speeds, &old_speeds, &save_speeds, &save_board)?;

    let mut out = BTreeMap::new();
    out.insert("job".to_string(), Value::Str(job_id.to_string()));
    out.insert("effective_risk".to_string(), Value::Str(eff_risk.clone()));
    out.insert("unmodified".to_string(), Value::Bool(unmodified));
    out.insert("speed".to_string(), Value::Int(speeds.get(&eff_risk).speed as i64));
    out.insert("streak".to_string(), Value::Int(speeds.get(&eff_risk).streak as i64));
    Ok(Value::Object(out))
}

pub fn undo_merge(repo: &Path, job_id: &str, target_branch: &str) -> Result<Value, String> {
    validate_job_id(job_id)?;
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    let mut speeds = load_speeds(repo)?;
    let job_snap = board
        .find(job_id)
        .ok_or_else(|| format!("job '{job_id}' not found on board"))?
        .clone();
    if job_snap.merge_commit.is_empty() || job_snap.status != "done" {
        return Err(format!("job '{job_id}' has no merge to undo"));
    }

    let inside = safe_git(repo, &["merge-base", "--is-ancestor", &job_snap.merge_commit, target_branch])?;
    if !inside.status.success() {
        return Err(format!(
            "merge {} is no longer in {target_branch}, so there is nothing to undo",
            job_snap.merge_commit
        ));
    }
    let dirty = safe_git(repo, &["status", "--porcelain", "--untracked-files=no"])?;
    if !dirty.status.success() || code_changed(&dirty.stdout) {
        return Err("The project has uncommitted changes, so nothing was undone. Save or undo them first.".to_string());
    }
    let merge_parent2 = safe_git(repo, &["rev-parse", "--verify", &format!("{}^2", job_snap.merge_commit)])?;
    let was_clean_merge = merge_parent2.status.success()
        && !job_snap.commit_hash.is_empty()
        && String::from_utf8_lossy(&merge_parent2.stdout).trim() == job_snap.commit_hash;

    let co = safe_git(repo, &["checkout", "-q", target_branch])?;
    if !co.status.success() {
        return Err(format!(
            "checkout {target_branch} failed: {}",
            String::from_utf8_lossy(&co.stderr)
        ));
    }
    let rev = safe_git(repo, &["revert", "-m", "1", "--no-edit", &job_snap.merge_commit])?;
    if !rev.status.success() {
        let _ = safe_git(repo, &["revert", "--abort"]);
        return Err(format!(
            "git revert -m 1 {} failed: {}",
            job_snap.merge_commit,
            String::from_utf8_lossy(&rev.stderr)
        ));
    }

    let eff_risk = if !job_snap.effective_risk.is_empty() {
        job_snap.effective_risk.clone()
    } else {
        job_snap.risk.clone()
    };

    if job_snap.auto_merged {
        speeds.demote(&eff_risk);
        save_speeds(repo, &speeds)?;
    } else if was_clean_merge {
        speeds.undo_clean(&eff_risk);
        save_speeds(repo, &speeds)?;
    }

    for j in &mut board.jobs {
        if j.id == job_id || (j.status != "inbox" && j.depends_on.iter().any(|d| d == job_id)) {
            j.status = "parked".to_string();
            j.owner = None;
            j.auto_merged = false;
            j.note = format!("reverted merge {}", job_snap.merge_commit);
            j.updated_at = now_epoch();
        }
    }
    save_board(repo, &board)?;

    if let Ok(lesson_bin) = crate::captain::trusted_script(&["memory", "record-lesson"]) {
        let mut cmd = Command::new(&lesson_bin);
        crate::captain::clean_env(&mut cmd)
            .env("REINS_MAIN", repo)
            .args([
                "--tag",
                "auto-merge-undo",
                "--job",
                job_id,
                "--text",
                &format!("Undid merge {}; demoted {eff_risk} to speed 1", job_snap.merge_commit),
            ]);
        let _ = cmd.output();
    }

    let mut out = BTreeMap::new();
    out.insert("job".to_string(), Value::Str(job_id.to_string()));
    out.insert("status".to_string(), Value::Str("parked".to_string()));
    out.insert("effective_risk".to_string(), Value::Str(eff_risk.clone()));
    out.insert("speed".to_string(), Value::Int(speeds.get(&eff_risk).speed as i64));
    out.insert("streak".to_string(), Value::Int(speeds.get(&eff_risk).streak as i64));
    Ok(Value::Object(out))
}

#[cfg(test)]
mod approver_tests {
    use super::*;

    fn repo_with_settings(text: &str) -> PathBuf {
        let d = temp_dir("approver-test").unwrap();
        fs::create_dir_all(d.join(".reins")).unwrap();
        fs::write(d.join(".reins").join("settings.json"), text).unwrap();
        d
    }

    #[test]
    fn github_off_never_waits() {
        let d = repo_with_settings(r#"{"hands": {"github": {"on": false}}}"#);
        assert!(!github_on(&d));
        assert!(approvers_allow_merge(&d, "demo", "low", "abc"));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn a_slow_approver_check_is_stopped_at_its_time_limit() {
        let d = repo_with_settings(r#"{"hands": {"github": {"on": true}}}"#);
        let script = d.join("slow.py");
        fs::write(&script, "import time\ntime.sleep(30)\n").unwrap();
        let start = std::time::Instant::now();
        assert!(!run_approvers_script(&d, &script, "demo", "low", "abc", 1));
        assert!(start.elapsed().as_secs() < 10);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn a_slow_lock_check_is_stopped_at_its_time_limit() {
        let d = temp_dir("lock-slow-test").unwrap();
        let script = d.join("slow-lock");
        fs::write(&script, "#!/bin/sh\nsleep 30\n").unwrap();
        let _ = Command::new("chmod").arg("+x").arg(&script).status();
        let start = std::time::Instant::now();
        assert!(!run_lock_verify(&d, &script, "demo", &d.join("plan.md"), 1));
        assert!(start.elapsed().as_secs() < 10);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn github_on_without_the_script_waits() {
        let d = repo_with_settings(r#"{"hands": {"github": {"on": true}}}"#);
        assert!(github_on(&d));
        assert!(!approvers_allow_merge(&d, "demo", "low", "abc"));
        let _ = fs::remove_dir_all(&d);
    }
}

#[cfg(test)]
mod record_tests {
    use super::*;
    use crate::board::{Board, Speeds};

    fn git(d: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(d)
            .args(["-c", "user.email=t@example.com", "-c", "user.name=T", "-c", "commit.gpgsign=false"])
            .args(args)
            .status()
            .unwrap()
            .success();
        assert!(ok, "git {args:?} failed");
    }

    fn repo_on(branch: &str) -> PathBuf {
        let d = temp_dir("record-test").unwrap();
        git(&d, &["init", "-q", "-b", branch]);
        git(&d, &["commit", "-q", "--allow-empty", "-m", "base"]);
        d
    }

    #[test]
    fn enqueue_runs_the_guard_inside_the_board_lock_and_keeps_the_flags() {
        let d = repo_on("main");
        git(&d, &["checkout", "-q", "-b", "job/q1"]);
        fs::write(d.join("q1.txt"), "work").unwrap();
        git(&d, &["add", "-A"]);
        git(&d, &["commit", "-q", "-m", "work"]);
        let sha = git_rev(&d, "HEAD").unwrap();
        git(&d, &["checkout", "-q", "main"]);
        crate::board::init_board(&d).unwrap();
        crate::board::add_job(&d, "q1", Some("low"), vec!["q1.txt".to_string()], vec![], true, true).unwrap();
        crate::board::transition_job(&d, "q1", "verified", Some(&sha), None).unwrap();
        GUARD_SAW_LOCK.store(false, Ordering::SeqCst);
        let _ = enqueue_verified(&d, "q1");
        assert!(GUARD_SAW_LOCK.load(Ordering::SeqCst), "the guard ran without the board lock");
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn a_failed_speeds_write_never_reaches_the_board_write() {
        let d = repo_on("main");
        let (old, new) = (Speeds::default(), Speeds::default());
        let board_calls = std::cell::Cell::new(0);
        let r = write_record(
            &d,
            &Board::default(),
            &new,
            &old,
            &|_, _| Err("speeds disk full".to_string()),
            &|_, _| {
                board_calls.set(board_calls.get() + 1);
                Ok(())
            },
        );
        assert_eq!(r.unwrap_err(), "speeds disk full");
        assert_eq!(board_calls.get(), 0);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn a_failed_board_write_puts_the_streak_back() {
        let d = repo_on("main");
        let mut old = Speeds::default();
        old.record_clean("low");
        save_speeds(&d, &old).unwrap();
        let mut new = old.clone();
        new.record_clean("low");
        let r = write_record(&d, &Board::default(), &new, &old, &save_speeds, &|_, _| Err("board disk full".to_string()));
        assert_eq!(r.unwrap_err(), "board disk full");
        assert_eq!(load_speeds(&d).unwrap().get("low").streak, old.get("low").streak);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn a_refused_reset_is_reported_as_not_taken_back() {
        let d = repo_on("main");
        let before = git_rev(&d, "HEAD").unwrap();
        fs::write(d.join(".git").join("index.lock"), "").unwrap();
        let said = take_back_merge(&d, &before, "board write failed");
        assert!(said.contains("could not be taken back"), "{said}");
        assert!(said.contains("board write failed"), "{said}");
        fs::remove_file(d.join(".git").join("index.lock")).unwrap();
        assert!(take_back_merge(&d, &before, "x").contains("was taken back"));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn the_main_branch_follows_the_project() {
        let trunk = repo_on("trunk");
        assert!(current_main_branch(&trunk).is_err(), "trunk is unknown without a setting");
        fs::create_dir_all(trunk.join(".reins")).unwrap();
        fs::write(trunk.join(".reins").join("settings.json"), "{\"main_branch\": \"trunk\"}").unwrap();
        assert_eq!(project_main_branch(&trunk), "trunk");
        assert_eq!(current_main_branch(&trunk).unwrap(), "trunk");

        let dev = repo_on("develop");
        git(&dev, &["update-ref", "refs/remotes/origin/develop", "HEAD"]);
        git(&dev, &["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop"]);
        fs::create_dir_all(dev.join(".reins")).unwrap();
        fs::write(dev.join(".reins").join("settings.json"), "{\"main_branch\": \"other\"}").unwrap();
        assert_eq!(project_main_branch(&dev), "develop", "origin/HEAD wins over the setting");
        assert_eq!(current_main_branch(&dev).unwrap(), "develop");

        let old = repo_on("master");
        assert_eq!(project_main_branch(&old), "master");
        let both = repo_on("main");
        git(&both, &["branch", "master"]);
        assert_eq!(project_main_branch(&both), "main");
        for d in [trunk, dev, old, both] {
            let _ = fs::remove_dir_all(&d);
        }
    }
}
