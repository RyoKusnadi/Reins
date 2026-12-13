use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::json::{self, Value};

const LOCK_EX: i32 = 2;
const LOCK_UN: i32 = 8;
const F_SETFD: i32 = 2;
const FD_CLOEXEC: i32 = 1;
const EINTR: i32 = 4;

static TMP_SEQ: AtomicUsize = AtomicUsize::new(0);

extern "C" {
    fn flock(fd: i32, operation: i32) -> i32;
    fn fcntl(fd: i32, cmd: i32, ...) -> i32;
}

pub struct BoardLock {
    file: File,
}

impl BoardLock {
    pub fn acquire(repo: &Path) -> Result<Self, String> {
        let board_dir = repo.join(".reins").join("board");
        fs::create_dir_all(&board_dir).map_err(|e| format!("create board dir: {e}"))?;
        let lock_path = board_dir.join("board.lock");
        let file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .open(&lock_path)
            .map_err(|e| format!("open board.lock: {e}"))?;
        let fd = file.as_raw_fd();
        unsafe {
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            loop {
                if flock(fd, LOCK_EX) == 0 {
                    break;
                }
                if io::Error::last_os_error().raw_os_error() != Some(EINTR) {
                    return Err(format!("flock board.lock: {}", io::Error::last_os_error()));
                }
            }
        }
        Ok(Self { file })
    }
}

/// Test helper: true when another handle holds the board lock right now.
#[cfg(test)]
pub fn lock_is_held(repo: &Path) -> bool {
    const LOCK_NB: i32 = 4;
    let Ok(file) = OpenOptions::new().create(true).read(true).write(true).open(repo.join(".reins").join("board").join("board.lock")) else {
        return false;
    };
    let fd = file.as_raw_fd();
    let got = unsafe { flock(fd, LOCK_EX | LOCK_NB) } == 0;
    if got {
        unsafe {
            let _ = flock(fd, LOCK_UN);
        }
    }
    !got
}

impl Drop for BoardLock {
    fn drop(&mut self) {
        let fd = self.file.as_raw_fd();
        unsafe {
            let _ = flock(fd, LOCK_UN);
        }
    }
}

pub fn atomic_write(path: &Path, content: &[u8]) -> Result<(), String> {
    let parent = path.parent().ok_or("missing parent directory")?;
    fs::create_dir_all(parent).map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(
        ".{}.tmp-{}-{}",
        path.file_name().and_then(|s| s.to_str()).unwrap_or("file"),
        std::process::id(),
        seq
    );
    let tmp_path = parent.join(tmp_name);
    {
        let mut f = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&tmp_path)
            .map_err(|e| format!("create {}: {e}", tmp_path.display()))?;
        f.write_all(content).map_err(|e| format!("write tmp: {e}"))?;
        f.sync_all().map_err(|e| format!("fsync tmp: {e}"))?;
    }
    fs::rename(&tmp_path, path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("rename to {}: {e}", path.display())
    })
}

pub fn now_epoch() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[derive(Clone, Debug)]
pub struct Job {
    pub id: String,
    pub status: String,
    pub risk: String,
    pub areas: Vec<String>,
    pub depends_on: Vec<String>,
    pub owner: Option<String>,
    pub manual: bool,
    pub second_yes_checks: bool,
    pub commit_hash: String,
    pub base_hash: String,
    pub locked_risk: String,
    pub effective_risk: String,
    pub merge_commit: String,
    pub auto_merged: bool,
    pub note: String,
    pub updated_at: u64,
}

impl Job {
    pub fn to_value(&self) -> Value {
        let mut map = BTreeMap::new();
        map.insert("id".to_string(), Value::Str(self.id.clone()));
        map.insert("status".to_string(), Value::Str(self.status.clone()));
        map.insert("risk".to_string(), Value::Str(self.risk.clone()));
        map.insert(
            "areas".to_string(),
            Value::Array(self.areas.iter().cloned().map(Value::Str).collect()),
        );
        map.insert(
            "depends_on".to_string(),
            Value::Array(self.depends_on.iter().cloned().map(Value::Str).collect()),
        );
        map.insert(
            "owner".to_string(),
            match &self.owner {
                Some(o) => Value::Str(o.clone()),
                None => Value::Null,
            },
        );
        map.insert("manual".to_string(), Value::Bool(self.manual));
        map.insert("second_yes_checks".to_string(), Value::Bool(self.second_yes_checks));
        map.insert("commit_hash".to_string(), Value::Str(self.commit_hash.clone()));
        map.insert("base_hash".to_string(), Value::Str(self.base_hash.clone()));
        map.insert("locked_risk".to_string(), Value::Str(self.locked_risk.clone()));
        map.insert("effective_risk".to_string(), Value::Str(self.effective_risk.clone()));
        map.insert("merge_commit".to_string(), Value::Str(self.merge_commit.clone()));
        map.insert("auto_merged".to_string(), Value::Bool(self.auto_merged));
        map.insert("note".to_string(), Value::Str(self.note.clone()));
        map.insert("updated_at".to_string(), Value::Int(self.updated_at as i64));
        Value::Object(map)
    }

    pub fn from_value(v: &Value) -> Result<Self, String> {
        let obj = v.as_object().ok_or("job entry must be an object")?;
        let get_str = |k: &str, default: &str| -> String {
            obj.get(k).and_then(|x| x.as_str()).unwrap_or(default).to_string()
        };
        let get_str_vec = |k: &str| -> Vec<String> {
            obj.get(k)
                .and_then(|x| x.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(str::to_string))
                        .collect()
                })
                .unwrap_or_default()
        };
        let owner = match obj.get("owner") {
            Some(Value::Str(s)) if !s.is_empty() => Some(s.clone()),
            _ => None,
        };
        Ok(Self {
            id: get_str("id", ""),
            status: get_str("status", "ready"),
            risk: get_str("risk", "low"),
            areas: get_str_vec("areas"),
            depends_on: get_str_vec("depends_on"),
            owner,
            manual: obj.get("manual").and_then(|x| x.as_bool()).unwrap_or(false),
            second_yes_checks: obj.get("second_yes_checks").and_then(|x| x.as_bool()).unwrap_or(false),
            commit_hash: get_str("commit_hash", ""),
            base_hash: get_str("base_hash", ""),
            locked_risk: get_str("locked_risk", "low"),
            effective_risk: get_str("effective_risk", ""),
            merge_commit: get_str("merge_commit", ""),
            auto_merged: obj.get("auto_merged").and_then(|x| x.as_bool()).unwrap_or(false),
            note: get_str("note", ""),
            updated_at: obj.get("updated_at").and_then(|x| x.as_i64()).unwrap_or(0) as u64,
        })
    }

    pub fn is_active(&self) -> bool {
        matches!(
            self.status.as_str(),
            "claimed" | "building" | "checking" | "review" | "verified" | "merge_queue"
        )
    }
}

#[derive(Clone, Debug)]
pub struct RiskSpeed {
    pub speed: u8,
    pub streak: u32,
}

#[derive(Clone, Debug)]
pub struct Speeds {
    pub low: RiskSpeed,
    pub medium: RiskSpeed,
    pub high: RiskSpeed,
}

impl Default for Speeds {
    fn default() -> Self {
        Self {
            low: RiskSpeed { speed: 1, streak: 0 },
            medium: RiskSpeed { speed: 1, streak: 0 },
            high: RiskSpeed { speed: 1, streak: 0 },
        }
    }
}

impl Speeds {
    pub fn get_mut(&mut self, risk: &str) -> &mut RiskSpeed {
        match risk {
            "low" => &mut self.low,
            "medium" => &mut self.medium,
            _ => &mut self.high,
        }
    }

    pub fn get(&self, risk: &str) -> &RiskSpeed {
        match risk {
            "low" => &self.low,
            "medium" => &self.medium,
            _ => &self.high,
        }
    }

    pub fn record_clean(&mut self, risk: &str) {
        match risk {
            "low" => {
                self.low.streak = self.low.streak.saturating_add(1);
                if self.low.streak >= 20 {
                    self.low.speed = 2;
                }
            }
            "medium" => {
                self.medium.streak = self.medium.streak.saturating_add(1);
                if self.medium.streak >= 20 {
                    self.medium.speed = 2;
                }
            }
            _ => {
                self.high.streak = self.high.streak.saturating_add(1);
                self.high.speed = 1;
            }
        }
    }

    pub fn undo_clean(&mut self, risk: &str) {
        let rs = self.get_mut(risk);
        rs.streak = rs.streak.saturating_sub(1);
        if risk != "high" && rs.streak < 20 {
            rs.speed = 1;
        }
    }

    pub fn reset_streak(&mut self, risk: &str) {
        let rs = self.get_mut(risk);
        rs.streak = 0;
    }

    pub fn demote(&mut self, risk: &str) {
        let rs = self.get_mut(risk);
        rs.streak = 0;
        rs.speed = 1;
    }

    pub fn to_value(&self) -> Value {
        let mut root = BTreeMap::new();
        for (name, rs) in [("low", &self.low), ("medium", &self.medium), ("high", &self.high)] {
            let mut m = BTreeMap::new();
            m.insert("speed".to_string(), Value::Int(rs.speed as i64));
            m.insert("streak".to_string(), Value::Int(rs.streak as i64));
            root.insert(name.to_string(), Value::Object(m));
        }
        Value::Object(root)
    }

    pub fn from_value(v: &Value) -> Self {
        let parse_entry = |k: &str| -> RiskSpeed {
            let speed = v
                .get(k)
                .and_then(|o| o.get("speed"))
                .and_then(|x| x.as_i64())
                .unwrap_or(1)
                .clamp(1, 2) as u8;
            let streak = v
                .get(k)
                .and_then(|o| o.get("streak"))
                .and_then(|x| x.as_i64())
                .unwrap_or(0)
                .max(0) as u32;
            if k == "high" {
                RiskSpeed { speed: 1, streak }
            } else {
                RiskSpeed { speed, streak }
            }
        };
        Self {
            low: parse_entry("low"),
            medium: parse_entry("medium"),
            high: parse_entry("high"),
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct Board {
    pub jobs: Vec<Job>,
}

/// A job the human set aside for good. The branch and the job copy stay on disk; the board no longer waits on it.
pub const DROPPED: &str = "dropped";

impl Board {
    /// Why a job that is not running yet is waiting, in plain words. Empty when nothing holds it.
    pub fn waiting_reasons(&self, job: &Job) -> Vec<String> {
        if !matches!(job.status.as_str(), "inbox" | "ready") {
            return Vec::new();
        }
        let mut why = Vec::new();
        for dep in &job.depends_on {
            match self.find(dep) {
                Some(d) if d.status == "done" => {}
                Some(d) if d.status == DROPPED => why.push(format!("Waiting for {dep}, which was dropped")),
                _ => why.push(format!("Waiting for {dep}")),
            }
        }
        for other in &self.jobs {
            if other.id != job.id && other.is_active() && job_areas_overlap(&job.areas, &other.areas) {
                why.push(format!("Shares files with {}", other.id));
            }
        }
        why
    }

    pub fn to_value(&self) -> Value {
        let mut root = BTreeMap::new();
        root.insert("version".to_string(), Value::Int(1));
        root.insert(
            "jobs".to_string(),
            Value::Array(self.jobs.iter().map(Job::to_value).collect()),
        );
        Value::Object(root)
    }

    pub fn from_value(v: &Value) -> Result<Self, String> {
        let arr = v
            .get("jobs")
            .and_then(|x| x.as_array())
            .ok_or("board.json missing jobs array")?;
        let mut jobs = Vec::with_capacity(arr.len());
        for item in arr {
            jobs.push(Job::from_value(item)?);
        }
        Ok(Self { jobs })
    }

    pub fn find(&self, id: &str) -> Option<&Job> {
        self.jobs.iter().find(|j| j.id == id)
    }

    pub fn find_mut(&mut self, id: &str) -> Option<&mut Job> {
        self.jobs.iter_mut().find(|j| j.id == id)
    }

    pub fn promote(&mut self) -> Vec<String> {
        let done_ids: Vec<String> = self
            .jobs
            .iter()
            .filter(|j| j.status == "done")
            .map(|j| j.id.clone())
            .collect();
        let mut promoted = Vec::new();
        for job in &mut self.jobs {
            if job.status == "inbox"
                && job.note != crate::ask::WAITING_FOR_PLAN
                && job.depends_on.iter().all(|d| done_ids.iter().any(|x| x == d))
            {
                job.status = "ready".to_string();
                job.updated_at = now_epoch();
                promoted.push(job.id.clone());
            }
        }
        promoted
    }
}

pub fn normalize_area(raw: &str) -> String {
    let mut s = raw.trim().trim_matches('`').trim_matches('"').trim_matches('\'').to_string();
    while let Some(rest) = s.strip_prefix("./") {
        s = rest.to_string();
    }
    if s == "." {
        return String::new();
    }
    while s.ends_with("/**") {
        s.truncate(s.len() - 3);
    }
    while s.ends_with("/*") {
        s.truncate(s.len() - 2);
    }
    while s.ends_with('/') && s.len() > 1 {
        s.pop();
    }
    if s == "." {
        return String::new();
    }
    s
}

#[derive(Clone, Copy)]
enum GlobTok {
    Char(u8),
    Star,
    GlobStar,
}

fn tokenize_glob(s: &str) -> Vec<GlobTok> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if i + 1 < bytes.len() && bytes[i] == b'*' && bytes[i + 1] == b'*' {
            while i < bytes.len() && bytes[i] == b'*' {
                i += 1;
            }
            out.push(GlobTok::GlobStar);
        } else if bytes[i] == b'*' {
            while i < bytes.len() && bytes[i] == b'*' {
                i += 1;
            }
            out.push(GlobTok::Star);
        } else {
            out.push(GlobTok::Char(bytes[i]));
            i += 1;
        }
    }
    out
}

fn globs_intersect(a: &str, b: &str) -> bool {
    let ta = tokenize_glob(a);
    let tb = tokenize_glob(b);
    let (m, n) = (ta.len(), tb.len());
    let mut dp = vec![vec![false; n + 1]; m + 1];
    dp[0][0] = true;
    for i in 1..=m {
        dp[i][0] = dp[i - 1][0] && matches!(ta[i - 1], GlobTok::Star | GlobTok::GlobStar);
    }
    for j in 1..=n {
        dp[0][j] = dp[0][j - 1] && matches!(tb[j - 1], GlobTok::Star | GlobTok::GlobStar);
    }
    for i in 1..=m {
        for j in 1..=n {
            dp[i][j] = match (ta[i - 1], tb[j - 1]) {
                (GlobTok::GlobStar, _) | (_, GlobTok::GlobStar) => dp[i - 1][j] || dp[i][j - 1],
                (GlobTok::Star, GlobTok::Char(b'/')) => dp[i - 1][j],
                (GlobTok::Char(b'/'), GlobTok::Star) => dp[i][j - 1],
                (GlobTok::Star, _) | (_, GlobTok::Star) => dp[i - 1][j] || dp[i][j - 1],
                (GlobTok::Char(x), GlobTok::Char(y)) => x == y && dp[i - 1][j - 1],
            };
        }
    }
    dp[m][n]
}

fn area_candidates(norm: &str) -> Vec<String> {
    let mut out = vec![norm.to_string()];
    if norm.contains("/**/") {
        let mut collapsed = norm.to_string();
        while collapsed.contains("/**/") {
            collapsed = collapsed.replace("/**/", "/");
        }
        out.push(collapsed);
    }
    if !norm.ends_with("/**") {
        let base = out.clone();
        for item in base {
            out.push(format!("{item}/**"));
        }
    }
    out
}

pub fn areas_overlap(a: &str, b: &str) -> bool {
    let na = normalize_area(a);
    let nb = normalize_area(b);
    if na.is_empty() || nb.is_empty() || na == "*" || nb == "*" {
        return true;
    }
    if na == nb {
        return true;
    }
    let a_dir = format!("{na}/");
    let b_dir = format!("{nb}/");
    if nb.starts_with(&a_dir) || na.starts_with(&b_dir) {
        return true;
    }
    if na.contains('*') || nb.contains('*') {
        let ac = area_candidates(&na);
        let bc = area_candidates(&nb);
        for ca in &ac {
            for cb in &bc {
                if globs_intersect(ca, cb) {
                    return true;
                }
            }
        }
    }
    false
}

pub fn job_areas_overlap(left: &[String], right: &[String]) -> bool {
    if left.is_empty() || right.is_empty() {
        return true;
    }
    for a in left {
        for b in right {
            if areas_overlap(a, b) {
                return true;
            }
        }
    }
    false
}

pub fn parse_risk(raw: &str) -> Option<String> {
    let low = raw.trim().to_ascii_lowercase();
    if low.starts_with("low") {
        Some("low".to_string())
    } else if low.starts_with("medium") {
        Some("medium".to_string())
    } else if low.starts_with("high") {
        Some("high".to_string())
    } else {
        None
    }
}

pub fn parse_plan_metadata(repo: &Path, job: &str) -> (String, Vec<String>) {
    let plan_path = repo.join("plans").join(job).join("plan.md");
    let Ok(text) = fs::read_to_string(plan_path) else {
        return ("low".to_string(), Vec::new());
    };
    let mut section = String::new();
    let mut risk = "low".to_string();
    let mut areas = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("## ") {
            section = rest.trim().to_string();
            continue;
        }
        if section == "Risk" && !trimmed.is_empty() {
            if let Some(r) = parse_risk(trimmed) {
                risk = r;
            }
        } else if section == "Areas it touches" {
            let mut rest = trimmed;
            while let Some(start) = rest.find('`') {
                let after = &rest[start + 1..];
                if let Some(end) = after.find('`') {
                    let token = after[..end].trim();
                    if !token.is_empty() {
                        areas.push(token.to_string());
                    }
                    rest = &after[end + 1..];
                } else {
                    break;
                }
            }
        }
    }
    (risk, areas)
}

pub fn load_board(repo: &Path) -> Result<Board, String> {
    let p = repo.join(".reins").join("board").join("board.json");
    if !p.is_file() {
        return Ok(Board::default());
    }
    let text = fs::read_to_string(&p).map_err(|e| format!("read {}: {e}", p.display()))?;
    let val = json::parse(&text)?;
    Board::from_value(&val)
}

pub fn save_board(repo: &Path, board: &Board) -> Result<(), String> {
    let p = repo.join(".reins").join("board").join("board.json");
    atomic_write(&p, board.to_value().to_pretty_string().as_bytes())
}

pub fn load_speeds(repo: &Path) -> Result<Speeds, String> {
    let p = repo.join(".reins").join("board").join("speeds.json");
    if !p.is_file() {
        return Ok(Speeds::default());
    }
    let text = fs::read_to_string(&p).map_err(|e| format!("read {}: {e}", p.display()))?;
    let val = json::parse(&text)?;
    Ok(Speeds::from_value(&val))
}

pub fn save_speeds(repo: &Path, speeds: &Speeds) -> Result<(), String> {
    let p = repo.join(".reins").join("board").join("speeds.json");
    atomic_write(&p, speeds.to_value().to_pretty_string().as_bytes())
}

pub fn init_board(repo: &Path) -> Result<(), String> {
    let _lock = BoardLock::acquire(repo)?;
    if !repo.join(".reins").join("board").join("board.json").is_file() {
        save_board(repo, &Board::default())?;
    }
    if !repo.join(".reins").join("board").join("speeds.json").is_file() {
        save_speeds(repo, &Speeds::default())?;
    }
    Ok(())
}

pub fn validate_job_id(id: &str) -> Result<(), String> {
    if id.is_empty()
        || id == "."
        || id == ".."
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return Err(format!("invalid job id '{id}'"));
    }
    Ok(())
}

/// A new job may wait only for jobs that are on the board, never for itself, and never in a circle.
fn check_depends_on(board: &Board, id: &str, depends_on: &[String]) -> Result<(), String> {
    for dep in depends_on {
        if dep == id {
            return Err(format!("job '{id}' cannot wait for itself"));
        }
        if board.find(dep).is_none() {
            return Err(format!("job '{dep}' is not on the board, so '{id}' cannot wait for it"));
        }
    }
    let mut seen: Vec<&str> = Vec::new();
    let mut todo: Vec<&str> = depends_on.iter().map(String::as_str).collect();
    while let Some(next) = todo.pop() {
        if next == id {
            return Err(format!("job '{id}' cannot wait for a job that waits for it (a circle of waiting)"));
        }
        if seen.contains(&next) {
            continue;
        }
        seen.push(next);
        if let Some(job) = board.find(next) {
            todo.extend(job.depends_on.iter().map(String::as_str));
        }
    }
    Ok(())
}

pub fn add_job(
    repo: &Path,
    id: &str,
    risk: Option<&str>,
    areas: Vec<String>,
    depends_on: Vec<String>,
    manual: bool,
    second_yes: bool,
) -> Result<Job, String> {
    validate_job_id(id)?;
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    if board.find(id).is_some() {
        return Err(format!("job '{id}' already exists on board"));
    }
    check_depends_on(&board, id, &depends_on)?;
    let (plan_risk, plan_areas) = parse_plan_metadata(repo, id);
    let final_risk = match risk {
        Some(r) => parse_risk(r).ok_or_else(|| format!("unknown risk '{r}'"))?,
        None => plan_risk,
    };
    let final_areas = if areas.is_empty() { plan_areas } else { areas };
    let deps_done = depends_on
        .iter()
        .all(|d| board.find(d).map(|j| j.status == "done").unwrap_or(false));
    let status = if depends_on.is_empty() || deps_done {
        "ready".to_string()
    } else {
        "inbox".to_string()
    };
    let job = Job {
        id: id.to_string(),
        status,
        risk: final_risk.clone(),
        areas: final_areas,
        depends_on,
        owner: None,
        manual,
        second_yes_checks: second_yes,
        commit_hash: String::new(),
        base_hash: String::new(),
        locked_risk: final_risk,
        effective_risk: String::new(),
        merge_commit: String::new(),
        auto_merged: false,
        note: String::new(),
        updated_at: now_epoch(),
    };
    board.jobs.push(job.clone());
    save_board(repo, &board)?;
    Ok(job)
}

pub fn add_ask_job(repo: &Path, id: &str, risk: &str, areas: Vec<String>) -> Result<Job, String> {
    validate_job_id(id)?;
    let final_risk = parse_risk(risk).ok_or_else(|| format!("unknown risk '{risk}'"))?;
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    if board.find(id).is_some() {
        return Err(format!("job '{id}' already exists on board"));
    }
    let job = Job {
        id: id.to_string(),
        status: "inbox".to_string(),
        risk: final_risk.clone(),
        areas,
        depends_on: Vec::new(),
        owner: None,
        manual: false,
        second_yes_checks: false,
        commit_hash: String::new(),
        base_hash: String::new(),
        locked_risk: final_risk,
        effective_risk: String::new(),
        merge_commit: String::new(),
        auto_merged: false,
        note: crate::ask::WAITING_FOR_PLAN.to_string(),
        updated_at: now_epoch(),
    };
    board.jobs.push(job.clone());
    save_board(repo, &board)?;
    Ok(job)
}

pub fn promote_jobs(repo: &Path) -> Result<Vec<String>, String> {
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    let promoted = board.promote();
    save_board(repo, &board)?;
    Ok(promoted)
}

pub fn claim_job(repo: &Path, owner: &str, specific_job: Option<&str>) -> Result<Value, String> {
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    let active_areas: Vec<(String, Vec<String>)> = board
        .jobs
        .iter()
        .filter(|j| j.is_active())
        .map(|j| (j.id.clone(), j.areas.clone()))
        .collect();

    let idx = board.jobs.iter().position(|j| {
        if let Some(target) = specific_job {
            if j.id != target {
                return false;
            }
        }
        if j.status != "ready" || j.owner.is_some() {
            return false;
        }
        !active_areas
            .iter()
            .any(|(other_id, areas)| other_id != &j.id && job_areas_overlap(&j.areas, areas))
    });

    let Some(i) = idx else {
        return Err("no eligible ready job available to claim".to_string());
    };
    board.jobs[i].status = "claimed".to_string();
    board.jobs[i].owner = Some(owner.to_string());
    board.jobs[i].updated_at = now_epoch();
    let job_id = board.jobs[i].id.clone();
    save_board(repo, &board)?;

    let mut out = BTreeMap::new();
    out.insert("job".to_string(), Value::Str(job_id));
    out.insert("status".to_string(), Value::Str("claimed".to_string()));
    out.insert("owner".to_string(), Value::Str(owner.to_string()));
    Ok(Value::Object(out))
}

pub fn transition_job(
    repo: &Path,
    id: &str,
    new_status: &str,
    commit: Option<&str>,
    note: Option<&str>,
) -> Result<Job, String> {
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    let job = board
        .find_mut(id)
        .ok_or_else(|| format!("job '{id}' not found on board"))?;
    if new_status == "ready" && job.note == crate::ask::WAITING_FOR_PLAN && !repo.join("plans").join(id).join("plan.md").is_file() {
        return Err(format!("job '{id}' is waiting for its plan"));
    }
    job.status = new_status.to_string();
    if matches!(new_status, "done" | "parked" | "ready" | PAUSED) {
        job.owner = None;
    }
    if let Some(c) = commit {
        job.commit_hash = c.to_string();
    }
    if let Some(n) = note {
        job.note = n.to_string();
    }
    job.updated_at = now_epoch();
    let updated = job.clone();
    if new_status == "done" {
        board.promote();
    }
    save_board(repo, &board)?;
    Ok(updated)
}

/// The board-changing routes (Park, Try again, Drop) move a job in one board-lock section:
/// the status check, `before` and the write all happen under the lock, so a merge claim can't slip between them.
/// A job that is merging, queued or done is never in `from`. If `before` fails, the job is left alone.
pub fn guarded_move(
    repo: &Path,
    id: &str,
    from: &[&str],
    to: &str,
    note: &str,
    before: impl FnOnce() -> Result<(), String>,
) -> Result<Job, (u16, String)> {
    let _lock = BoardLock::acquire(repo).map_err(|e| (500, e))?;
    let mut board = load_board(repo).map_err(|e| (500, e))?;
    let job = board
        .find_mut(id)
        .ok_or_else(|| (404, format!("job '{id}' not found on board")))?;
    if !from.contains(&job.status.as_str()) {
        return Err((409, format!("The job is {}, so it can't be moved to {to}.", job.status)));
    }
    before().map_err(|e| (409, e))?;
    job.status = to.to_string();
    job.owner = None;
    job.note = note.to_string();
    job.updated_at = now_epoch();
    let updated = job.clone();
    save_board(repo, &board).map_err(|e| (500, e))?;
    Ok(updated)
}

pub const PAUSED: &str = "paused";
pub const WOKE_NOTE: &str = "usage limit reset; resuming";

fn pause_resume_at(repo: &Path, id: &str) -> Option<u64> {
    validate_job_id(id).ok()?;
    let text = fs::read_to_string(repo.join(".reins").join("state").join(format!("{id}.pause.json"))).ok()?;
    let at = crate::json::parse(&text).ok()?.get("resume_at")?.as_i64()?;
    u64::try_from(at).ok()
}

pub fn wake_paused(repo: &Path, now: u64) -> Result<Vec<String>, String> {
    let _lock = BoardLock::acquire(repo)?;
    let mut board = load_board(repo)?;
    let mut woke = Vec::new();
    for job in board.jobs.iter_mut().filter(|j| j.status == PAUSED) {
        if pause_resume_at(repo, &job.id).is_some_and(|at| at > now) {
            continue;
        }
        job.status = "ready".to_string();
        job.owner = None;
        job.note = WOKE_NOTE.to_string();
        job.updated_at = now_epoch();
        woke.push(job.id.clone());
    }
    if !woke.is_empty() {
        save_board(repo, &board)?;
    }
    Ok(woke)
}

pub fn safe_git(dir: &Path, args: &[&str]) -> Result<std::process::Output, String> {
    Command::new("/usr/bin/git")
        .arg("-C")
        .arg(dir)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .args([
            "-c", "core.fsmonitor=",
            "-c", "core.hooksPath=/dev/null",
            "-c", "core.pager=cat",
            "-c", "protocol.file.allow=never",
            "-c", "commit.gpgsign=false",
        ])
        .args(args)
        .output()
        .map_err(|e| format!("git {:?}: {e}", args))
}

pub fn read_locked_risk(repo: &Path, job: &str, fallback: &str) -> String {
    let p = repo.join(".reins").join("locks").join(format!("{job}.json"));
    let Ok(text) = fs::read_to_string(p) else {
        return fallback.to_string();
    };
    let Ok(val) = json::parse(&text) else {
        return "high".to_string();
    };
    val.get("risk")
        .and_then(|x| x.as_str())
        .and_then(parse_risk)
        .unwrap_or_else(|| fallback.to_string())
}

pub fn resolve_main_repo(repo_arg: Option<PathBuf>) -> Result<PathBuf, String> {
    if let Some(p) = repo_arg {
        return fs::canonicalize(&p).map_err(|e| format!("bad --repo {}: {e}", p.display()));
    }
    if let Ok(env_main) = std::env::var("REINS_MAIN") {
        if !env_main.is_empty() {
            return fs::canonicalize(&env_main).map_err(|e| format!("bad REINS_MAIN: {e}"));
        }
    }
    let out = safe_git(Path::new("."), &["rev-parse", "--path-format=absolute", "--git-common-dir"])?;
    if out.status.success() {
        let common = String::from_utf8_lossy(&out.stdout).trim().to_string();
        if let Some(parent) = Path::new(&common).parent() {
            return fs::canonicalize(parent).map_err(|e| format!("canonicalize repo: {e}"));
        }
    }
    std::env::current_dir().map_err(|e| format!("cwd: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn area_overlap_prefix_and_disjoint() {
        assert!(areas_overlap("src/", "src/api.rs"));
        assert!(areas_overlap("src/api.rs", "src/"));
        assert!(areas_overlap("./checks/*.sh", "checks/demo.sh"));
        assert!(!areas_overlap("src/", "docs/"));
        assert!(!areas_overlap("src/a.rs", "src/b.rs"));
    }

    #[test]
    fn speeds_high_never_promotes() {
        let mut s = Speeds::default();
        for _ in 0..25 {
            s.record_clean("high");
        }
        assert_eq!(s.high.speed, 1);
        for _ in 0..20 {
            s.record_clean("low");
        }
        assert_eq!(s.low.speed, 2);
        s.demote("low");
        assert_eq!(s.low.speed, 1);
        assert_eq!(s.low.streak, 0);
    }

    #[test]
    fn area_overlap_wildcard_vs_wildcard() {
        assert!(areas_overlap("src/*.rs", "src/api.*"));
        assert!(!areas_overlap("src/*.rs", "src/*.py"));
    }

    #[test]
    fn speeds_unknown_risk_never_promotes() {
        let mut s = Speeds::default();
        for _ in 0..25 {
            s.record_clean("unknown");
        }
        assert_eq!(s.high.speed, 1);
    }

    #[test]
    fn area_overlap_repo_root_dot() {
        assert!(areas_overlap(".", "src/a.rs"));
        assert!(areas_overlap("./", "src/a.rs"));
    }

    #[test]
    fn area_overlap_wildcard_vs_directory_prefix() {
        assert!(areas_overlap("src/*/foo.rs", "src/sub/"));
        assert!(areas_overlap("src/sub/", "src/*/foo.rs"));
        assert!(areas_overlap("src/**/foo.rs", "src/sub/"));
        assert!(areas_overlap("src/**/foo.rs", "src/foo.rs"));
        assert!(areas_overlap("*/api.rs", "src/"));
        assert!(!areas_overlap("src/*.rs", "src/*.py"));
        assert!(!areas_overlap("src/*/foo.rs", "docs/"));
        assert!(!areas_overlap("src/*.rs", "src/sub/"));
    }

    #[test]
    fn validate_job_id_rejects_traversal() {
        assert!(validate_job_id("job-1_a.b").is_ok());
        assert!(validate_job_id("../etc").is_err());
        assert!(validate_job_id("..").is_err());
        assert!(validate_job_id("a/b").is_err());
    }

    #[test]
    fn depends_on_must_name_known_jobs_without_loops() {
        let repo = std::env::temp_dir().join(format!("reins-board-deps-{}", std::process::id()));
        let _ = fs::remove_dir_all(&repo);
        fs::create_dir_all(&repo).unwrap();
        init_board(&repo).unwrap();
        add_job(&repo, "base", Some("low"), vec!["b.txt".into()], vec![], false, false).unwrap();
        let unknown = add_job(&repo, "kid", Some("low"), vec!["k.txt".into()], vec!["ghost".into()], false, false).unwrap_err();
        assert!(unknown.contains("ghost") && unknown.contains("not on the board"), "{unknown}");
        let own = add_job(&repo, "me", Some("low"), vec!["m.txt".into()], vec!["me".into()], false, false).unwrap_err();
        assert!(own.contains("itself"), "{own}");
        assert!(load_board(&repo).unwrap().find("kid").is_none() && load_board(&repo).unwrap().find("me").is_none());
        let mut board = load_board(&repo).unwrap();
        let mut old = board.find("base").unwrap().clone();
        old.id = "old".to_string();
        old.depends_on = vec!["newer".to_string()];
        board.jobs.push(old);
        save_board(&repo, &board).unwrap();
        let cycle = add_job(&repo, "newer", Some("low"), vec!["n.txt".into()], vec!["old".into()], false, false).unwrap_err();
        assert!(cycle.contains("circle") || cycle.contains("loop"), "{cycle}");
        assert!(add_job(&repo, "fine", Some("low"), vec!["f.txt".into()], vec!["base".into()], false, false).is_ok());
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn waiting_ask_needs_its_plan_before_ready() {
        let repo = std::env::temp_dir().join(format!("reins-board-askgate-{}", std::process::id()));
        let _ = fs::remove_dir_all(&repo);
        fs::create_dir_all(repo.join("plans/ask-one")).unwrap();
        init_board(&repo).unwrap();
        add_ask_job(&repo, "ask-one", "low", vec![]).unwrap();
        assert!(transition_job(&repo, "ask-one", "ready", None, Some("plan approved")).is_err());
        transition_job(&repo, "ask-one", "parked", None, None).unwrap();
        assert!(transition_job(&repo, "ask-one", "ready", None, None).is_err());
        fs::write(repo.join("plans/ask-one/plan.md"), "# Plan\n").unwrap();
        let job = transition_job(&repo, "ask-one", "ready", None, Some("plan approved")).unwrap();
        assert_eq!(job.status, "ready");
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn guarded_move_refuses_done_and_merge_queue_jobs_and_runs_before_under_the_lock() {
        let repo = std::env::temp_dir().join(format!("reins-board-guarded-{}", std::process::id()));
        let _ = fs::remove_dir_all(&repo);
        fs::create_dir_all(&repo).unwrap();
        init_board(&repo).unwrap();
        for id in ["fin", "queued", "stuck"] {
            add_job(&repo, id, Some("low"), vec![format!("{id}.txt")], vec![], false, false).unwrap();
        }
        transition_job(&repo, "fin", "done", None, None).unwrap();
        transition_job(&repo, "queued", "merge_queue", None, None).unwrap();
        transition_job(&repo, "stuck", "parked", None, None).unwrap();
        for id in ["fin", "queued"] {
            let err = guarded_move(&repo, id, &["parked"], "ready", "x", || panic!("before must not run")).unwrap_err();
            assert_eq!(err.0, 409);
        }
        let err = guarded_move(&repo, "stuck", &["parked"], "ready", "x", || Err("no".to_string())).unwrap_err();
        assert_eq!(err, (409, "no".to_string()));
        assert_eq!(load_board(&repo).unwrap().find("stuck").unwrap().status, "parked");
        let held = guarded_move(&repo, "stuck", &["parked"], "ready", "again", || Ok(())).unwrap();
        assert_eq!((held.status.as_str(), held.note.as_str()), ("ready", "again"));
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn dropped_is_a_retired_status_and_dependants_say_so() {
        let repo = std::env::temp_dir().join(format!("reins-board-dropped-{}", std::process::id()));
        let _ = fs::remove_dir_all(&repo);
        fs::create_dir_all(&repo).unwrap();
        init_board(&repo).unwrap();
        add_job(&repo, "base", Some("low"), vec!["a.txt".into()], vec![], false, false).unwrap();
        add_job(&repo, "child", Some("low"), vec!["b.txt".into()], vec!["base".into()], false, false).unwrap();
        add_job(&repo, "rival", Some("low"), vec!["a.txt".into()], vec![], false, false).unwrap();
        let board = load_board(&repo).unwrap();
        assert_eq!(board.waiting_reasons(board.find("child").unwrap()), vec!["Waiting for base".to_string()]);
        transition_job(&repo, "base", "claimed", None, None).unwrap();
        let board = load_board(&repo).unwrap();
        assert_eq!(board.waiting_reasons(board.find("rival").unwrap()), vec!["Shares files with base".to_string()]);
        transition_job(&repo, "base", DROPPED, None, Some("Dropped by you")).unwrap();
        let board = load_board(&repo).unwrap();
        assert!(!board.find("base").unwrap().is_active());
        assert_eq!(board.waiting_reasons(board.find("child").unwrap()), vec!["Waiting for base, which was dropped".to_string()]);
        assert!(board.waiting_reasons(board.find("rival").unwrap()).is_empty());
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn wake_moves_only_paused_jobs_whose_reset_passed() {
        let repo = std::env::temp_dir().join(format!("reins-board-wake-{}", std::process::id()));
        let _ = fs::remove_dir_all(&repo);
        fs::create_dir_all(repo.join(".reins/state")).unwrap();
        init_board(&repo).unwrap();
        for id in ["due", "later", "nofile", "other"] {
            add_job(&repo, id, Some("low"), vec![], vec![], false, false).unwrap();
        }
        for id in ["due", "later", "nofile"] {
            transition_job(&repo, id, PAUSED, None, Some("paused at the usage limit")).unwrap();
        }
        fs::write(repo.join(".reins/state/due.pause.json"), "{\"resume_at\": 1000}").unwrap();
        fs::write(repo.join(".reins/state/later.pause.json"), "{\"resume_at\": 3000}").unwrap();
        let mut woke = wake_paused(&repo, 2000).unwrap();
        woke.sort();
        assert_eq!(woke, vec!["due".to_string(), "nofile".to_string()]);
        let board = load_board(&repo).unwrap();
        let status = |id: &str| board.jobs.iter().find(|j| j.id == id).unwrap().status.clone();
        assert_eq!(status("due"), "ready");
        assert_eq!(status("later"), PAUSED);
        assert_eq!(status("other"), "ready");
        assert_eq!(wake_paused(&repo, 4000).unwrap(), vec!["later".to_string()]);
        let _ = fs::remove_dir_all(&repo);
    }
}
