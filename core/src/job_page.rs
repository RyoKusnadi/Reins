use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use crate::ask::WAITING_FOR_PLAN;
use crate::board::{load_board, validate_job_id, Job};
use crate::json::{self, Value};

pub const MAX_READ_BYTES: u64 = 65_536;
pub const MAX_EXCERPT_CHARS: usize = 600;
const READABLE_EXTENSIONS: &[&str] = &["md", "json", "log"];
const MAX_LEARN_LINES: usize = 5;

pub const LOOP: &[(&str, &str, &str)] = &[
    ("ask", "Ask", "You"),
    ("research", "Research", "Researcher"),
    ("plan", "Plan", "Captain"),
    ("build", "Build", "Autopilot"),
    ("check", "Prove", "Gates"),
    ("review", "Review", "Reviewer"),
    ("merge", "Ship", "You"),
    ("learn", "Learn", "Memory"),
];

pub const DONE: &str = "done";
pub const NOW: &str = "now";
pub const WAITS: &str = "waits";
pub const PARKED: &str = "parked";
pub const PAUSED: &str = "paused";
pub const NOT_YET: &str = "";

pub fn read_inside(canon_repo: &Path, rel: &Path) -> Option<String> {
    read_inside_with(canon_repo, rel, READABLE_EXTENSIONS)
}

pub fn read_inside_with(canon_repo: &Path, rel: &Path, extensions: &[&str]) -> Option<String> {
    read_inside_from(canon_repo, rel, extensions, false)
}

pub fn read_inside_tail(canon_repo: &Path, rel: &Path) -> Option<String> {
    read_inside_from(canon_repo, rel, READABLE_EXTENSIONS, true)
}

fn read_inside_from(canon_repo: &Path, rel: &Path, extensions: &[&str], from_end: bool) -> Option<String> {
    let ext = rel.extension()?.to_str()?;
    if !extensions.contains(&ext) {
        return None;
    }
    let top = canon_repo.join(rel.components().next()?);
    let canon = fs::canonicalize(canon_repo.join(rel)).ok()?;
    let runtime = canon_repo.join(".reins").join("runtime");
    if !canon.starts_with(&top) || canon.starts_with(&runtime) || !canon.is_file() {
        return None;
    }
    let canon_ext = canon.extension().and_then(|e| e.to_str())?;
    if !extensions.contains(&canon_ext) {
        return None;
    }
    let mut file = File::open(&canon).ok()?;
    if from_end {
        let len = file.metadata().ok()?.len();
        file.seek(SeekFrom::Start(len.saturating_sub(MAX_READ_BYTES))).ok()?;
    }
    let mut text = Vec::new();
    file.take(MAX_READ_BYTES).read_to_end(&mut text).ok()?;
    Some(String::from_utf8_lossy(&text).into_owned())
}

fn clip(lines: Vec<&str>) -> String {
    clip_text(&lines.join("\n"))
}

pub fn clip_text(joined: &str) -> String {
    if joined.chars().count() <= MAX_EXCERPT_CHARS {
        return joined.to_string();
    }
    let mut out: String = joined.chars().take(MAX_EXCERPT_CHARS - 1).collect();
    out.push('…');
    out
}

pub fn excerpt(text: &str) -> String {
    clip(text.lines().map(str::trim_end).filter(|l| !l.trim().is_empty()).collect())
}

fn excerpt_tail(text: &str) -> String {
    let lines: Vec<&str> = text.lines().map(str::trim_end).filter(|l| !l.trim().is_empty()).collect();
    let mut kept: Vec<&str> = Vec::new();
    let mut size = 0;
    for line in lines.iter().rev() {
        size += line.chars().count() + 1;
        if size > MAX_EXCERPT_CHARS && !kept.is_empty() {
            break;
        }
        kept.push(line);
    }
    kept.reverse();
    clip(kept)
}

fn section(md: &str, heading: &str) -> String {
    let target = format!("## {heading}");
    md.lines()
        .skip_while(|l| l.trim() != target)
        .skip(1)
        .take_while(|l| !l.trim_start().starts_with("## "))
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

pub fn leg_states(status: &str, has_plan: bool, decision: &str) -> Vec<&'static str> {
    let (current, state) = match status {
        "inbox" if !has_plan => ("plan", NOW),
        "inbox" if decision == "approved" => ("build", NOT_YET),
        "inbox" => ("plan", WAITS),
        "ready" | "claimed" | "building" => ("build", NOW),
        "checking" => ("check", NOW),
        "review" => ("review", NOW),
        "verified" => ("merge", WAITS),
        "merge_queue" => ("merge", NOW),
        "done" => return LOOP.iter().map(|_| DONE).collect(),
        "parked" => ("build", PARKED),
        "paused" => ("build", PAUSED),
        _ => ("ask", NOW),
    };
    let at = LOOP.iter().position(|(k, _, _)| *k == current).unwrap_or(0);
    LOOP.iter()
        .enumerate()
        .map(|(i, _)| match i.cmp(&at) {
            std::cmp::Ordering::Less => DONE,
            std::cmp::Ordering::Equal => state,
            std::cmp::Ordering::Greater => NOT_YET,
        })
        .collect()
}

struct Leg {
    file: String,
    excerpt: String,
    tags: Vec<String>,
}

impl Leg {
    fn new(file: &str, excerpt: String) -> Self {
        Self { file: file.to_string(), excerpt, tags: Vec::new() }
    }
}

pub fn preview_link(canon_repo: &Path, id: &str, now: f64) -> Option<Value> {
    let path = canon_repo.join(".reins").join("runtime").join("preview").join(format!("{id}.json"));
    let meta = fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() || meta.len() > 4096 || fs::canonicalize(&path).ok()? != path {
        return None;
    }
    let record = json::parse(&fs::read_to_string(&path).ok()?).ok()?;
    let url = record.get("url")?.as_str()?.to_string();
    let expires = record.get("expires")?.as_f64()?;
    if expires <= now || !is_preview_url(&url) {
        return None;
    }
    let mut m = BTreeMap::new();
    m.insert("url".to_string(), Value::Str(url));
    m.insert("expires".to_string(), Value::Int(expires as i64));
    Some(Value::Object(m))
}

fn is_preview_url(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("http://127.0.0.1:") else { return false };
    let Some((port, token)) = rest.split_once('/') else { return false };
    let Some(token) = token.strip_suffix('/') else { return false };
    !port.is_empty()
        && port.len() <= 5
        && port.bytes().all(|b| b.is_ascii_digit())
        && (20..=64).contains(&token.len())
        && token.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn read_json(canon_repo: &Path, rel: &Path) -> Option<Value> {
    json::parse(&read_inside(canon_repo, rel)?).ok()
}

fn research_note(canon_repo: &Path, id: &str, plan_md: &str) -> Option<(String, String)> {
    let own = format!("research/{id}.md");
    let mut candidates = vec![own];
    for word in plan_md.split(|c: char| c.is_whitespace() || matches!(c, '`' | '(' | ')' | ',' | '[' | ']')) {
        let word = word.trim_end_matches(['.', ':', ';']);
        if word.starts_with("research/") && word.ends_with(".md") && !candidates.iter().any(|c| c == word) {
            candidates.push(word.to_string());
        }
    }
    candidates.into_iter().find_map(|rel| {
        let text = read_inside(canon_repo, Path::new(&rel))?;
        Some((rel, excerpt(&text)))
    })
}

fn mentions(text: &str, id: &str) -> bool {
    text.match_indices(id).any(|(at, _)| {
        let before = text[..at].chars().next_back();
        let after = text[at + id.len()..].chars().next();
        let edge = |c: Option<char>| c.map_or(true, |c| !(c.is_ascii_alphanumeric() || c == '-' || c == '_'));
        edge(before) && edge(after)
    })
}

fn learn_lines(canon_repo: &Path, id: &str) -> String {
    let mut found = Vec::new();
    for rel in ["memory/lessons.md", "memory/decisions.md"] {
        if let Some(text) = read_inside(canon_repo, Path::new(rel)) {
            found.extend(text.lines().filter(|l| mentions(l, id)).map(|l| l.trim().to_string()));
        }
    }
    found.truncate(MAX_LEARN_LINES);
    clip(found.iter().map(String::as_str).collect())
}

/// The one next thing a human can do on this job. `action` names the button; "none" means just wait.
fn next_step(status: &str, has_plan: bool, decision: &str) -> Value {
    let (label, place, action) = match status {
        "inbox" if !has_plan => ("Write the plan", "Plan", "write-plan"),
        "inbox" if decision == "approved" => ("Start the build", "Build", "dispatch"),
        "inbox" => ("Approve the plan", "Plan", "approve"),
        "ready" => ("Start the build", "Build", "dispatch"),
        "claimed" | "building" => ("The build is running", "Build", "none"),
        "checking" => ("The checks are running", "Prove", "none"),
        "review" => ("A second AI is reviewing", "Review", "none"),
        "verified" => ("Add to your project", "Ship", "merge"),
        "merge_queue" => ("Waiting in the merge queue", "Ship", "none"),
        "done" => ("Added to your project", "Learn", "none"),
        "parked" | "paused" => ("Waiting for you to restart it", "Build", "none"),
        _ => ("Write the plan", "Plan", "write-plan"),
    };
    let mut m = BTreeMap::new();
    m.insert("label".to_string(), Value::Str(label.to_string()));
    m.insert("where".to_string(), Value::Str(place.to_string()));
    m.insert("action".to_string(), Value::Str(action.to_string()));
    Value::Object(m)
}

/// The one rule for "the app may restart this stopped job", shared by the job page and the routes. It fails closed: only a state the autopilot wrote with stop_kind 1 or 2 and humans_only false passes. A missing state, a legacy state with no stop_kind, or text that says sign 3 is refused.
pub fn retry_allowed(state: Option<&Value>) -> bool {
    let Some(state) = state else { return false };
    let kind = state.get("stop_kind").and_then(|v| v.as_i64());
    let humans_only = state.get("humans_only").and_then(|v| v.as_bool());
    let text_says_sign_3 = state.get("status").and_then(|v| v.as_str()).is_some_and(|s| s.contains("sign 3"));
    matches!(kind, Some(1) | Some(2)) && humans_only == Some(false) && !text_says_sign_3
}

/// Reads `.reins/state/<id>.json` and applies `retry_allowed`. An unreadable file counts as not allowed.
pub fn retry_allowed_for(repo: &Path, id: &str) -> bool {
    let text = fs::read_to_string(repo.join(".reins").join("state").join(format!("{id}.json"))).ok();
    retry_allowed(text.and_then(|t| json::parse(&t).ok()).as_ref())
}

/// Why a parked job stopped, read from the files the autopilot writes:
/// `.reins/state/<job>.json` (status "stopped (sign N)" and a reason) and `plans/<job>/report.md`.
/// Null for a job that is not parked. Asks that touch the tripwires are marked humans-only with the command a human runs; the app never runs it.
pub fn stop_info(canon_repo: &Path, job: &Job) -> Value {
    if job.status != "parked" {
        return Value::Null;
    }
    let state = read_json(canon_repo, &Path::new(".reins").join("state").join(format!("{}.json", job.id)));
    let status = state.as_ref().and_then(|s| s.get("status")).and_then(|v| v.as_str()).unwrap_or("").to_string();
    let reason = state.as_ref().and_then(|s| s.get("reason")).and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    let reason = if reason.is_empty() { job.note.clone() } else { reason };
    let sign = status
        .split("sign ")
        .nth(1)
        .and_then(|rest| rest.chars().next())
        .filter(|c| matches!(c, '1' | '2' | '3'))
        .map(|c| c.to_string())
        .unwrap_or_default();
    let report = read_inside(canon_repo, &Path::new("plans").join(&job.id).join("report.md")).map(|t| excerpt(&t)).unwrap_or_default();
    let kind = state.as_ref().and_then(|s| s.get("stop_kind")).and_then(|v| v.as_i64()).map(|k| k.to_string());
    let sign = kind.unwrap_or(sign);
    let humans_only = state.as_ref().and_then(|s| s.get("humans_only")).and_then(|v| v.as_bool()).unwrap_or(false);
    let can_retry = retry_allowed(state.as_ref());
    let builder = read_json(canon_repo, &Path::new("plans").join(&job.id).join("ask.json"))
        .and_then(|a| a.get("options").and_then(|o| o.get("builder")).and_then(|b| b.as_str()).map(|b| b.to_string()))
        .unwrap_or_default();
    let tool = if builder == "antigravity" { "agy" } else { "claude" };
    let mut m = BTreeMap::new();
    m.insert("sign".to_string(), Value::Str(sign));
    m.insert("reason".to_string(), Value::Str(reason));
    m.insert("report".to_string(), Value::Str(report));
    m.insert("humans_only".to_string(), Value::Bool(humans_only));
    m.insert("can_retry".to_string(), Value::Bool(can_retry));
    m.insert(
        "command".to_string(),
        Value::Str(if humans_only { format!("cd {} && REINS_HANDS_ON=1 {}", canon_repo.display(), tool) } else { String::new() }),
    );
    Value::Object(m)
}

const STALE_HEARTBEAT_SECONDS: i64 = 120;

/// The run in progress, read from the heartbeat file and the job-state file that run-job already writes. Null when no run is on.
fn live_info(canon_repo: &Path, job: &Job, state: Option<&Value>, now: u64) -> Value {
    if !matches!(job.status.as_str(), "claimed" | "building" | "checking" | "review") {
        return Value::Null;
    }
    let runtime = Path::new(".reins").join("runtime").join(&job.id);
    let Some(beat) = json::parse(&read_tail(canon_repo, &runtime.join("heartbeat.json"))).ok() else { return Value::Null };
    let stage = beat.get("stage").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let round = beat.get("round").and_then(|v| v.as_i64()).unwrap_or(0);
    let beat_at = beat.get("updated_at").and_then(|v| v.as_str()).and_then(crate::health::parse_iso_utc_epoch).unwrap_or(0);
    let age = if beat_at == 0 { -1 } else { now.saturating_sub(beat_at) as i64 };
    let max_rounds = state.and_then(|s| s.get("caps")).and_then(|c| c.get("max_rounds")).and_then(|v| v.as_i64()).unwrap_or(3);
    let last_check = read_tail(canon_repo, &runtime.join("last.log"))
        .lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .map(|l| l.trim().chars().take(160).collect::<String>())
        .unwrap_or_default();
    let mut m = BTreeMap::new();
    m.insert("stage".to_string(), Value::Str(stage));
    m.insert("round".to_string(), Value::Int(round));
    m.insert("max_rounds".to_string(), Value::Int(max_rounds));
    m.insert("age_seconds".to_string(), Value::Int(age));
    m.insert("stale".to_string(), Value::Bool(age < 0 || age > STALE_HEARTBEAT_SECONDS));
    m.insert("last_check".to_string(), Value::Str(last_check));
    Value::Object(m)
}

/// The last 8 KB of a small file inside the project, or nothing.
fn read_tail(canon_repo: &Path, rel: &Path) -> String {
    let path = canon_repo.join(rel);
    let Ok(meta) = fs::symlink_metadata(&path) else { return String::new() };
    if !meta.is_file() || fs::canonicalize(&path).ok().as_deref() != Some(path.as_path()) {
        return String::new();
    }
    let Ok(mut f) = File::open(&path) else { return String::new() };
    let len = meta.len();
    if len > 8192 && f.seek(SeekFrom::Start(len - 8192)).is_err() {
        return String::new();
    }
    let mut buf = Vec::new();
    let _ = f.take(8192).read_to_end(&mut buf);
    String::from_utf8_lossy(&buf).to_string()
}

pub fn job_page(repo: &Path, id: &str) -> Result<Value, (u16, String)> {
    validate_job_id(id).map_err(|e| (400, e))?;
    let canon_repo: PathBuf = fs::canonicalize(repo).map_err(|e| (500, format!("can't read the repo: {e}")))?;
    let board = load_board(repo).map_err(|e| (404, e))?;
    let job: &Job = board.find(id).ok_or_else(|| (404, format!("job '{id}' not found on board")))?;
    let plan_dir = Path::new("plans").join(id);

    let plan_md = read_inside(&canon_repo, &plan_dir.join("plan.md"));
    let decision = read_json(&canon_repo, &plan_dir.join("decision.json"))
        .and_then(|v| v.get("decision").and_then(|d| d.as_str()).map(str::to_string))
        .unwrap_or_else(|| "pending".to_string());
    let ask = read_json(&canon_repo, &plan_dir.join("ask.json"));
    let state = read_json(&canon_repo, &Path::new(".reins").join("state").join(format!("{id}.json")));
    let plan_text = plan_md.clone().unwrap_or_default();

    let ask_leg = match ask.as_ref().and_then(|a| a.get("text")).and_then(|t| t.as_str()) {
        Some(text) => Leg::new(&format!("plans/{id}/ask.json"), excerpt(text)),
        None => Leg::new("", excerpt(&section(&plan_text, "Ask"))),
    };
    let research_leg = match research_note(&canon_repo, id, &plan_text) {
        Some((file, text)) => Leg::new(&file, text),
        None => Leg::new(&format!("research/{id}.md"), String::new()),
    };
    let mut plan_leg = match &plan_md {
        Some(md) => {
            let title = md.lines().find(|l| l.starts_with("# ")).unwrap_or("").trim_start_matches("# ");
            let mut leg = Leg::new(&format!("plans/{id}/plan.md"), excerpt(&format!("{title}\nRisk: {}", section(md, "Risk"))));
            leg.tags.push(format!("Decision · {decision}"));
            leg
        }
        None if job.note == WAITING_FOR_PLAN => Leg::new(&format!("plans/{id}/plan.md"), "Waits for the Captain to write the plan.".to_string()),
        None => Leg::new(&format!("plans/{id}/plan.md"), String::new()),
    };
    if plan_md.is_some() && job.locked_risk != job.risk && !job.locked_risk.is_empty() {
        plan_leg.tags.push(format!("Locked risk · {}", job.locked_risk));
    }
    let mut build_leg = Leg::new(
        &format!("plans/{id}/progress.md"),
        read_inside(&canon_repo, &plan_dir.join("progress.md")).map(|t| excerpt(&t)).unwrap_or_default(),
    );
    if let Some(st) = &state {
        for key in ["status", "rounds", "tokens"] {
            match st.get(key) {
                Some(Value::Str(s)) => build_leg.tags.push(format!("{key} · {s}")),
                Some(Value::Int(n)) => build_leg.tags.push(format!("{key} · {n}")),
                _ => {}
            }
        }
    }
    let check_rel = Path::new(".reins").join("jobs").join(id).join("checks").join("last.log");
    let check_leg = Leg::new(
        &format!(".reins/jobs/{id}/checks/last.log"),
        read_inside_tail(&canon_repo, &check_rel).map(|t| excerpt_tail(&t)).unwrap_or_default(),
    );
    let review_leg = Leg::new(
        &format!("reviews/{id}.md"),
        read_inside(&canon_repo, &Path::new("reviews").join(format!("{id}.md"))).map(|t| excerpt(&t)).unwrap_or_default(),
    );
    let mut merge_leg = Leg::new("", String::new());
    if job.risk == "high" {
        merge_leg.tags.push("High risk · always by hand".to_string());
    }
    if !job.merge_commit.is_empty() {
        merge_leg.tags.push(format!("Merged · {}", job.merge_commit));
    } else if !job.commit_hash.is_empty() {
        merge_leg.tags.push(format!("Commit · {}", job.commit_hash));
    }
    let learn_leg = Leg::new("memory/lessons.md · memory/decisions.md", learn_lines(&canon_repo, id));

    let legs = [ask_leg, research_leg, plan_leg, build_leg, check_leg, review_leg, merge_leg, learn_leg];
    let states = leg_states(&job.status, plan_md.is_some(), &decision);
    let leg_values: Vec<Value> = LOOP
        .iter()
        .zip(legs)
        .zip(states)
        .map(|(((key, name, who), leg), st)| {
            let mut m = BTreeMap::new();
            m.insert("key".to_string(), Value::Str(key.to_string()));
            m.insert("name".to_string(), Value::Str(name.to_string()));
            m.insert("who".to_string(), Value::Str(who.to_string()));
            m.insert("state".to_string(), Value::Str(st.to_string()));
            m.insert("file".to_string(), Value::Str(leg.file));
            m.insert("excerpt".to_string(), Value::Str(leg.excerpt));
            m.insert("tags".to_string(), Value::Array(leg.tags.into_iter().map(Value::Str).collect()));
            Value::Object(m)
        })
        .collect();

    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("job".to_string(), job.to_value());
    let now_secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    root.insert("live".to_string(), live_info(&canon_repo, job, state.as_ref(), now_secs));
    root.insert("state".to_string(), state.unwrap_or(Value::Null));
    root.insert("legs".to_string(), Value::Array(leg_values));
    root.insert("next".to_string(), next_step(&job.status, plan_md.is_some(), &decision));
    root.insert("stop".to_string(), stop_info(&canon_repo, job));
    let (ready, why) = match crate::merge_queue::merge_readiness(repo, id) {
        Ok(()) => (true, String::new()),
        Err(why) => (false, why),
    };
    let mut merge = BTreeMap::new();
    merge.insert("ready".to_string(), Value::Bool(ready));
    merge.insert("why".to_string(), Value::Str(why));
    merge.insert("undo".to_string(), Value::Bool(job.status == "done" && !job.merge_commit.is_empty()));
    root.insert("merge".to_string(), Value::Object(merge));
    root.insert("github_approve".to_string(), Value::Bool(crate::app_api::github_approve_ready(repo, job)));
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0);
    root.insert("preview".to_string(), preview_link(&canon_repo, id, now).unwrap_or(Value::Null));
    Ok(Value::Object(root))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::board::{add_ask_job, add_job, init_board, transition_job};

    fn temp_repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("reins-jobpage-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("plans")).unwrap();
        init_board(&dir).unwrap();
        fs::canonicalize(&dir).unwrap()
    }

    fn states(v: &Value) -> Vec<String> {
        v.get("legs").unwrap().as_array().unwrap().iter().map(|l| l.get("state").unwrap().as_str().unwrap().to_string()).collect()
    }

    fn parked_with_state(name: &str, state: &str) -> (PathBuf, Job) {
        let repo = temp_repo(name);
        add_job(&repo, "j", Some("low"), vec!["a.txt".into()], vec![], false, false).unwrap();
        transition_job(&repo, "j", "parked", None, Some("note text")).unwrap();
        fs::create_dir_all(repo.join(".reins/state")).unwrap();
        fs::write(repo.join(".reins/state/j.json"), state).unwrap();
        let job = load_board(&repo).unwrap().find("j").unwrap().clone();
        (repo, job)
    }

    fn iso(epoch: u64) -> String {
        let days = (epoch / 86400) as i64;
        let secs = epoch % 86400;
        let z = days + 719468;
        let era = z / 146097;
        let doe = z - era * 146097;
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let d = doy - (153 * mp + 2) / 5 + 1;
        let m = if mp < 10 { mp + 3 } else { mp - 9 };
        let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
        format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}+00:00", secs / 3600, secs % 3600 / 60, secs % 60)
    }

    #[test]
    fn live_run_shows_the_round_the_heartbeat_age_and_the_last_check_line() {
        let repo = temp_repo("live");
        add_job(&repo, "run", Some("low"), vec!["a.txt".into()], vec![], false, false).unwrap();
        transition_job(&repo, "run", "claimed", None, None).unwrap();
        fs::create_dir_all(repo.join(".reins/state")).unwrap();
        fs::write(repo.join(".reins/state/run.json"), r#"{"status":"active","rounds":2,"caps":{"max_rounds":3}}"#).unwrap();
        let dir = repo.join(".reins/runtime/run");
        fs::create_dir_all(&dir).unwrap();
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
        fs::write(dir.join("heartbeat.json"), format!(r#"{{"job":"run","stage":"proving","round":2,"tokens":10,"updated_at":"{}"}}"#, iso(now - 40))).unwrap();
        fs::write(dir.join("last.log"), "start\nFAIL cart-total: 2 != 3\n\n").unwrap();
        let page = job_page(&repo, "run").unwrap();
        let live = page.get("live").expect("a running job has a live block");
        assert_eq!(live.get("stage").unwrap().as_str(), Some("proving"));
        assert_eq!(live.get("round").unwrap().as_i64(), Some(2));
        assert_eq!(live.get("max_rounds").unwrap().as_i64(), Some(3));
        let age = live.get("age_seconds").unwrap().as_i64().unwrap();
        assert!((40..60).contains(&age), "age was {age}");
        assert_eq!(live.get("stale").unwrap().as_bool(), Some(false));
        assert_eq!(live.get("last_check").unwrap().as_str(), Some("FAIL cart-total: 2 != 3"));
        fs::write(dir.join("heartbeat.json"), format!(r#"{{"stage":"proving","round":2,"updated_at":"{}"}}"#, iso(now - 400))).unwrap();
        let old = job_page(&repo, "run").unwrap();
        assert_eq!(old.get("live").unwrap().get("stale").unwrap().as_bool(), Some(true));
        transition_job(&repo, "run", "ready", None, None).unwrap();
        assert_eq!(job_page(&repo, "run").unwrap().get("live"), Some(&Value::Null));
    }

    #[test]
    fn stop_info_reads_the_sign_and_humans_only_from_the_state_file() {
        let (repo, job) = parked_with_state("stop-a", r#"{"status":"stopped (sign 2)","reason":"stuck","stop_kind":2,"humans_only":false}"#);
        let s = stop_info(&repo, &job);
        assert_eq!(s.get("sign").unwrap().as_str(), Some("2"));
        assert_eq!(s.get("can_retry").unwrap().as_bool(), Some(true));
        let (repo_l, job_l) = parked_with_state("stop-legacy", r#"{"status":"stopped (sign 2)","reason":"old","humans_only":false}"#);
        assert_eq!(stop_info(&repo_l, &job_l).get("can_retry").unwrap().as_bool(), Some(false));
        assert!(!retry_allowed(None));
        assert!(!retry_allowed(json::parse(r#"{"status":"stopped (sign 3)","stop_kind":2,"humans_only":false}"#).ok().as_ref()));
        assert_eq!(s.get("command").unwrap().as_str(), Some(""));
        let (repo3, job3) = parked_with_state("stop-b", r#"{"status":"stopped (sign 3)","reason":"r"}"#);
        let s3 = stop_info(&repo3, &job3);
        assert_eq!(s3.get("sign").unwrap().as_str(), Some("3"));
        assert_eq!(s3.get("can_retry").unwrap().as_bool(), Some(false));
        let (repo_h, job_h) = parked_with_state("stop-c", r#"{"status":"stopped (sign 2)","stop_kind":2,"humans_only":true}"#);
        let sh = stop_info(&repo_h, &job_h);
        assert_eq!(sh.get("humans_only").unwrap().as_bool(), Some(true));
        assert_eq!(sh.get("can_retry").unwrap().as_bool(), Some(false));
        assert!(sh.get("command").unwrap().as_str().unwrap().ends_with("&& REINS_HANDS_ON=1 claude"));
        assert_eq!(stop_info(&repo, &Job { status: "ready".into(), ..job.clone() }), Value::Null);
    }

    #[test]
    fn every_status_maps_to_legs() {
        let at = |status: &str, plan: bool, decision: &str| {
            let s = leg_states(status, plan, decision);
            assert_eq!(s.len(), LOOP.len());
            s.iter().position(|x| *x != DONE).map(|i| (LOOP[i].0, s[i]))
        };
        assert_eq!(at("inbox", false, "pending"), Some(("plan", NOW)));
        assert_eq!(at("inbox", true, "pending"), Some(("plan", WAITS)));
        assert_eq!(at("inbox", true, "approved"), Some(("build", NOT_YET)));
        for s in ["ready", "claimed", "building"] {
            assert_eq!(at(s, true, "approved"), Some(("build", NOW)), "{s}");
        }
        assert_eq!(at("checking", true, "approved"), Some(("check", NOW)));
        assert_eq!(at("review", true, "approved"), Some(("review", NOW)));
        assert_eq!(at("verified", true, "approved"), Some(("merge", WAITS)));
        assert_eq!(at("merge_queue", true, "approved"), Some(("merge", NOW)));
        assert_eq!(at("done", true, "approved"), None);
        assert_eq!(at("parked", true, "approved"), Some(("build", PARKED)));
        assert_eq!(at("paused", true, "approved"), Some(("build", PAUSED)));
        assert_eq!(leg_states("parked", true, "approved").last(), Some(&NOT_YET));
    }

    #[test]
    fn waiting_ask_shows_the_ask() {
        let repo = temp_repo("ask");
        fs::create_dir_all(repo.join("plans/fix-typo")).unwrap();
        fs::write(repo.join("plans/fix-typo/ask.json"), r#"{"text":"Fix the <b>typo</b>"}"#).unwrap();
        add_ask_job(&repo, "fix-typo", "low", vec![]).unwrap();
        let page = job_page(&repo, "fix-typo").unwrap();
        let legs = page.get("legs").unwrap().as_array().unwrap();
        assert_eq!(legs[0].get("excerpt").unwrap().as_str(), Some("Fix the <b>typo</b>"));
        assert_eq!(legs[2].get("excerpt").unwrap().as_str(), Some("Waits for the Captain to write the plan."));
        assert_eq!(&states(&page)[..3], ["done", "done", "now"]);
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn full_job_reads_its_files() {
        let repo = temp_repo("full");
        fs::create_dir_all(repo.join("plans/demo")).unwrap();
        fs::create_dir_all(repo.join("reviews")).unwrap();
        fs::create_dir_all(repo.join("memory")).unwrap();
        fs::create_dir_all(repo.join("research")).unwrap();
        fs::create_dir_all(repo.join(".reins/state")).unwrap();
        fs::create_dir_all(repo.join(".reins/jobs/demo/checks")).unwrap();
        fs::write(repo.join("plans/demo/plan.md"), "# Plan: demo\n\n## Ask\n\nAdd it.\n\n## Risk\n\nLow. Notes in `research/demo-notes.md`.\n").unwrap();
        fs::write(repo.join("plans/demo/decision.json"), r#"{"decision":"approved"}"#).unwrap();
        fs::write(repo.join("plans/demo/progress.md"), "# Progress\n\n- [x] Step 1\n").unwrap();
        fs::write(repo.join("research/demo-notes.md"), "# Notes\nFound it.\n").unwrap();
        fs::write(repo.join("reviews/demo.md"), "# Review\n\n## Round 1: PASS\n").unwrap();
        fs::write(repo.join("memory/lessons.md"), "# Lessons\n\n- 2026-12-10, demo: test first.\n- 2026-12-10, demo-two: other.\n").unwrap();
        fs::write(repo.join(".reins/state/demo.json"), r#"{"status":"active","rounds":2,"tokens":900}"#).unwrap();
        let log: String = (0..400).map(|i| format!("line {i}\n")).collect();
        fs::write(repo.join(".reins/jobs/demo/checks/last.log"), log).unwrap();
        add_job(&repo, "demo", Some("low"), vec!["app.py".into()], vec![], false, false).unwrap();
        transition_job(&repo, "demo", "review", None, None).unwrap();

        let page = job_page(&repo, "demo").unwrap();
        let legs = page.get("legs").unwrap().as_array().unwrap();
        let ex = |i: usize| legs[i].get("excerpt").unwrap().as_str().unwrap().to_string();
        assert_eq!(ex(0), "Add it.");
        assert!(ex(1).contains("Found it."));
        assert!(ex(2).starts_with("Plan: demo"));
        assert!(ex(3).contains("Step 1"));
        assert!(ex(4).ends_with("line 399"), "{}", ex(4));
        assert!(ex(4).chars().count() <= MAX_EXCERPT_CHARS);
        assert!(ex(5).contains("PASS"));
        assert_eq!(ex(7), "- 2026-12-10, demo: test first.");
        assert_eq!(states(&page), ["done", "done", "done", "done", "done", "now", "", ""]);
        let tags = legs[3].get("tags").unwrap().as_array().unwrap();
        assert!(tags.iter().any(|t| t.as_str() == Some("rounds · 2")));
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn reads_stay_inside_the_repo() {
        let repo = temp_repo("walls");
        let outside = repo.with_extension("outside");
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("secret.md"), "outside words").unwrap();
        fs::create_dir_all(repo.join("reviews")).unwrap();
        std::os::unix::fs::symlink(outside.join("secret.md"), repo.join("reviews/leak.md")).unwrap();
        assert_eq!(read_inside(&repo, Path::new("reviews/leak.md")), None);
        fs::write(repo.join("reviews/key.pem"), "x").unwrap();
        assert_eq!(read_inside(&repo, Path::new("reviews/key.pem")), None);
        std::os::unix::fs::symlink(repo.join("reviews/key.pem"), repo.join("reviews/key.md")).unwrap();
        assert_eq!(read_inside(&repo, Path::new("reviews/key.md")), None);
        fs::create_dir_all(repo.join(".reins/runtime/demo")).unwrap();
        fs::write(repo.join(".reins/runtime/demo/web.json"), "{}").unwrap();
        std::os::unix::fs::symlink(repo.join(".reins/runtime/demo/web.json"), repo.join("reviews/runtime.json")).unwrap();
        assert_eq!(read_inside(&repo, Path::new("reviews/runtime.json")), None);
        fs::write(repo.join("reviews/big.md"), "x".repeat(200_000)).unwrap();
        assert_eq!(read_inside(&repo, Path::new("reviews/big.md")).unwrap().len() as u64, MAX_READ_BYTES);
        fs::create_dir_all(repo.join("docs")).unwrap();
        fs::write(repo.join("docs/other.md"), "another folder").unwrap();
        std::os::unix::fs::symlink(repo.join("docs/other.md"), repo.join("reviews/side.md")).unwrap();
        assert_eq!(read_inside(&repo, Path::new("reviews/side.md")), None);
        fs::write(repo.join("reviews/run.log"), format!("{}\nTHE END", "y".repeat(200_000))).unwrap();
        assert!(read_inside_tail(&repo, Path::new("reviews/run.log")).unwrap().ends_with("THE END"));
        assert!(matches!(job_page(&repo, "../etc"), Err((400, _))));
        assert!(matches!(job_page(&repo, "nope"), Err((404, _))));
        let _ = fs::remove_dir_all(&repo);
        let _ = fs::remove_dir_all(&outside);
    }

    #[test]
    fn preview_link_only_when_safe_and_fresh() {
        let repo = temp_repo("preview");
        let dir = repo.join(".reins/runtime/preview");
        fs::create_dir_all(&dir).unwrap();
        let good = "http://127.0.0.1:43210/AbCdEfGhIjKlMnOpQrStUvWxYz012345/";
        fs::write(dir.join("demo.json"), format!("{{\"url\": \"{good}\", \"expires\": 2000.5}}")).unwrap();
        let link = preview_link(&repo, "demo", 1000.0).unwrap();
        assert_eq!(link.get("url").unwrap().as_str(), Some(good));
        assert_eq!(preview_link(&repo, "demo", 3000.0), None);
        for bad in ["http://evil.example/AbCdEfGhIjKlMnOpQrStUvWxYz/", "javascript:alert(1)//127.0.0.1:1/aaaaaaaaaaaaaaaaaaaaaa/",
                    "http://127.0.0.1:43210/short/", "http://127.0.0.1:43210/AbCdEfGhIjKlMnOpQrStUvWx\"<b>/"] {
            fs::write(dir.join("bad.json"), Value::Object(BTreeMap::from([
                ("url".to_string(), Value::Str(bad.to_string())), ("expires".to_string(), Value::Int(5000))])).to_pretty_string()).unwrap();
            assert_eq!(preview_link(&repo, "bad", 1000.0), None, "{bad}");
        }
        std::os::unix::fs::symlink(dir.join("demo.json"), dir.join("link.json")).unwrap();
        assert_eq!(preview_link(&repo, "link", 1000.0), None);
        fs::write(dir.join("big.json"), "x".repeat(5000)).unwrap();
        assert_eq!(preview_link(&repo, "big", 1000.0), None);
        let _ = fs::remove_dir_all(&repo);
    }
}
