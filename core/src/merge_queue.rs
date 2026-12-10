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

fn is_safety_path(path: &str) -> bool {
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
    let lock_job = repo.join(".agents").join("skills").join("gates").join("lock-job");
    let plan_path = repo.join("plans").join(job_id).join("plan.md");
    if lock_job.is_file() && plan_path.is_file() {
        let Ok(out) = Command::new(&lock_job)
            .env("REINS_MAIN", repo)
            .args([
                "--job",
                job_id,
                "--repo",
                repo.to_str().unwrap_or("."),
                "--verify",
                plan_path.to_str().unwrap_or("."),
            ])
            .output()
        else {
            return false;
        };
        if !out.status.success() {
            return false;
        }
    }
    true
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
    let rsize_bin = repo.join(".agents").join("skills").join("reviewer").join("review-size");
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
    let sandbox = repo.join(".agents").join("skills").join("autopilot").join("sandbox");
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
    let secret_scan = repo
        .join(".agents")
        .join("skills")
        .join("secrets")
        .join("secret-scan");
    if !secret_scan.is_file() {
        return Err(format!("missing {}", secret_scan.display()));
    }
    let cfg = repo
        .join(".agents")
        .join("skills")
        .join("reviewer")
        .join("gitleaks.toml");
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
    let resolved_commit = git_rev(repo, &format!("{commit}^{{commit}}"))?;
    let _lock = BoardLock::acquire(repo)?;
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

pub fn github_pr_script(repo: &Path) -> PathBuf {
    repo.join(".agents").join("skills").join("hands").join("github-pr")
}

fn approvers_allow_merge(repo: &Path, job_id: &str, risk: &str, commit: &str) -> bool {
    if !github_on(repo) {
        return true;
    }
    let script = github_pr_script(repo);
    if !script.is_file() {
        return false;
    }
    Command::new("python3")
        .arg(&script)
        .arg("--repo")
        .arg(repo)
        .args(["approved", "--job", job_id, "--risk", risk, "--commit", commit])
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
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
    let resolved_merge = git_rev(repo, &format!("{merge_commit}^{{commit}}"))?;
    let _lock = BoardLock::acquire(repo)?;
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

    if unmodified {
        speeds.record_clean(&eff_risk);
    } else {
        speeds.reset_streak(&eff_risk);
    }
    save_speeds(repo, &speeds)?;

    if let Some(job) = board.find_mut(job_id) {
        job.status = "done".to_string();
        job.owner = None;
        job.merge_commit = resolved_merge;
        job.effective_risk = eff_risk.clone();
        job.updated_at = now_epoch();
    }
    board.promote();
    save_board(repo, &board)?;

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
    if job_snap.merge_commit.is_empty() {
        return Err(format!("job '{job_id}' has no merge_commit to undo"));
    }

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

    let lesson_bin = repo.join(".agents").join("skills").join("memory").join("record-lesson");
    if lesson_bin.is_file() {
        let _ = Command::new(&lesson_bin)
            .env("REINS_MAIN", repo)
            .args([
                "--tag",
                "auto-merge-undo",
                "--job",
                job_id,
                "--text",
                &format!("Undid merge {}; demoted {eff_risk} to speed 1", job_snap.merge_commit),
            ])
            .output();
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
    fn github_on_without_the_script_waits() {
        let d = repo_with_settings(r#"{"hands": {"github": {"on": true}}}"#);
        assert!(github_on(&d));
        assert!(!approvers_allow_merge(&d, "demo", "low", "abc"));
        let _ = fs::remove_dir_all(&d);
    }
}
