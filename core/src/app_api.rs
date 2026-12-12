use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crate::ask::{
    ask_id_base, check_ask_text, read_ask, recipe, resolve, Options, Reading, RecipeStep,
    OPTION_CHOICES, WAITING_FOR_PLAN,
};
use crate::board::{
    add_ask_job, add_job, atomic_write, init_board, load_board, load_speeds, now_epoch, promote_jobs,
    transition_job, validate_job_id,
};
use crate::health::{parse_iso_utc_epoch, run_health};
use crate::json::{self, Value};
use crate::runner::dispatch_job;

const MAX_HEADER_BYTES: usize = 32 * 1024;
const MAX_BODY_BYTES: usize = 262_144;
const MAX_CONCURRENT_CONNS: usize = 32;
const STREAM_CHUNK_BYTES: usize = 65_536;
const USAGE_GAUGE_TIMEOUT_SECS: u64 = 25;

static DISPATCH_ACTIVE: AtomicBool = AtomicBool::new(false);

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

struct DispatchGuard;

impl Drop for DispatchGuard {
    fn drop(&mut self) {
        DISPATCH_ACTIVE.store(false, Ordering::SeqCst);
    }
}

#[derive(Clone, Debug)]
pub struct AppConfig {
    pub repo: PathBuf,
    pub host: String,
    pub port: u16,
    pub port_file: Option<PathBuf>,
    pub nonce: String,
    pub quota_file: Option<PathBuf>,
    pub projects_home: Option<PathBuf>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum VoiceAction {
    AddJob {
        id: String,
        risk: Option<String>,
        areas: Vec<String>,
        depends_on: Vec<String>,
    },
    ReadyJob {
        id: String,
    },
    ApprovePlan {
        id: String,
        note: String,
    },
    RequestChange {
        id: String,
        note: String,
    },
    PromoteJobs,
    CheckHealth,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RangeOutcome {
    Full,
    Slice { start: u64, end: u64 },
    Unsatisfiable,
}

struct ConnGuard {
    gate: Arc<(Mutex<usize>, Condvar)>,
}

impl Drop for ConnGuard {
    fn drop(&mut self) {
        let (lock, cvar) = &*self.gate;
        if let Ok(mut active) = lock.lock() {
            *active = active.saturating_sub(1);
            cvar.notify_one();
        }
    }
}

fn acquire_conn_guard(gate: &Arc<(Mutex<usize>, Condvar)>) -> ConnGuard {
    let (lock, cvar) = &**gate;
    let mut active = lock.lock().expect("conn gate lock");
    while *active >= MAX_CONCURRENT_CONNS {
        active = cvar.wait(active).expect("conn gate wait");
    }
    *active += 1;
    ConnGuard {
        gate: Arc::clone(gate),
    }
}

pub fn generate_nonce() -> Result<String, String> {
    let mut file = File::open("/dev/urandom").map_err(|e| format!("open /dev/urandom: {e}"))?;
    let mut buf = [0u8; 24];
    file.read_exact(&mut buf)
        .map_err(|e| format!("read /dev/urandom: {e}"))?;
    let mut out = String::with_capacity(48);
    for b in buf {
        out.push_str(&format!("{b:02x}"));
    }
    Ok(out)
}

pub fn validate_bind_host(host: &str) -> Result<(), String> {
    if matches!(host, "127.0.0.1" | "localhost" | "::1") {
        Ok(())
    } else {
        Err(format!(
            "refusing non-loopback host '{host}' (only 127.0.0.1, localhost, or ::1 allowed)"
        ))
    }
}

pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn validate_host(host_header: Option<&str>, port: u16) -> bool {
    let Some(raw) = host_header else {
        return false;
    };
    let trimmed = raw.trim().to_ascii_lowercase();
    let expected_ip = format!("127.0.0.1:{port}");
    let expected_name = format!("localhost:{port}");
    let expected_v6 = format!("[::1]:{port}");
    trimmed == expected_ip || trimmed == expected_name || trimmed == expected_v6
}

fn validate_origin(origin_header: Option<&str>, port: u16) -> bool {
    let Some(raw) = origin_header else {
        return true;
    };
    let trimmed = raw.trim().to_ascii_lowercase();
    trimmed == format!("http://127.0.0.1:{port}")
        || trimmed == format!("http://localhost:{port}")
        || trimmed == format!("http://[::1]:{port}")
}

pub fn decode_percent_segment(raw: &str) -> Result<String, String> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err("incomplete percent escape".to_string());
            }
            let hex = std::str::from_utf8(&bytes[i + 1..i + 3])
                .map_err(|_| "invalid utf8 escape".to_string())?;
            let val = u8::from_str_radix(hex, 16)
                .map_err(|_| "invalid hex escape".to_string())?;
            if val == 0 {
                return Err("null byte in path".to_string());
            }
            out.push(val);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    let decoded = String::from_utf8(out).map_err(|_| "non-utf8 segment".to_string())?;
    if decoded.contains('/') || decoded.contains('\\') || decoded == "." || decoded == ".." {
        return Err("invalid path separator or traversal".to_string());
    }
    validate_job_id(&decoded)?;
    Ok(decoded)
}

pub fn parse_byte_range(header: Option<&str>, total: u64) -> RangeOutcome {
    let Some(raw) = header else {
        return RangeOutcome::Full;
    };
    let trimmed = raw.trim();
    if total == 0 {
        return RangeOutcome::Unsatisfiable;
    }
    let Some(spec) = trimmed.strip_prefix("bytes=") else {
        return RangeOutcome::Unsatisfiable;
    };
    if spec.contains(',') {
        return RangeOutcome::Unsatisfiable;
    }
    let Some((left, right)) = spec.split_once('-') else {
        return RangeOutcome::Unsatisfiable;
    };
    if left.is_empty() {
        let Ok(suffix) = right.trim().parse::<u64>() else {
            return RangeOutcome::Unsatisfiable;
        };
        if suffix == 0 {
            return RangeOutcome::Unsatisfiable;
        }
        let start = total.saturating_sub(suffix);
        return RangeOutcome::Slice {
            start,
            end: total - 1,
        };
    }
    let Ok(start) = left.trim().parse::<u64>() else {
        return RangeOutcome::Unsatisfiable;
    };
    if start >= total {
        return RangeOutcome::Unsatisfiable;
    }
    let end = if right.trim().is_empty() {
        total - 1
    } else {
        let Ok(parsed_end) = right.trim().parse::<u64>() else {
            return RangeOutcome::Unsatisfiable;
        };
        parsed_end.min(total - 1)
    };
    if start > end {
        return RangeOutcome::Unsatisfiable;
    }
    RangeOutcome::Slice { start, end }
}

pub fn estimate_cost_usd(
    input_tokens: i64,
    output_tokens: i64,
    cache_creation_tokens: i64,
    cache_read_tokens: i64,
) -> f64 {
    let raw = (input_tokens.max(0) as f64 * 3.0
        + output_tokens.max(0) as f64 * 15.0
        + cache_creation_tokens.max(0) as f64 * 3.75
        + cache_read_tokens.max(0) as f64 * 0.30)
        / 1_000_000.0;
    (raw * 1_000_000.0).round() / 1_000_000.0
}

fn clean_voice_token(tok: &str) -> String {
    tok.trim_end_matches(|c: char| matches!(c, '.' | '!' | '?' | ',' | ';' | ':'))
        .to_string()
}

pub fn parse_voice_command(transcript: &str) -> Result<VoiceAction, String> {
    let trimmed = transcript
        .trim()
        .trim_end_matches(|c: char| matches!(c, '.' | '!' | '?' | ',' | ';'));
    if trimmed.is_empty() {
        return Err("empty voice transcript".to_string());
    }
    let tokens: Vec<String> = trimmed
        .split_whitespace()
        .map(clean_voice_token)
        .filter(|s| !s.is_empty())
        .collect();
    if tokens.is_empty() {
        return Err("empty voice transcript".to_string());
    }
    let lower: Vec<String> = tokens.iter().map(|s| s.to_ascii_lowercase()).collect();

    if lower.len() >= 3 && (lower[0] == "add" || lower[0] == "create") && lower[1] == "job" {
        let id = tokens[2].clone();
        validate_job_id(&id)?;
        let mut risk: Option<String> = None;
        let mut areas: Vec<String> = Vec::new();
        let mut depends_on: Vec<String> = Vec::new();
        let mut i = 3;
        while i < tokens.len() {
            match lower[i].as_str() {
                "risk" => {
                    if i + 1 >= tokens.len() {
                        return Err("missing value after risk".to_string());
                    }
                    risk = Some(lower[i + 1].clone());
                    i += 2;
                }
                "area" | "areas" => {
                    if i + 1 >= tokens.len() {
                        return Err("missing value after areas".to_string());
                    }
                    for part in tokens[i + 1].split(',') {
                        let p = part.trim();
                        if !p.is_empty() {
                            areas.push(p.to_string());
                        }
                    }
                    i += 2;
                }
                "depend" | "depends" | "depends-on" => {
                    if i + 1 >= tokens.len() {
                        return Err("missing value after depends".to_string());
                    }
                    for part in tokens[i + 1].split(',') {
                        let p = part.trim();
                        if !p.is_empty() {
                            depends_on.push(p.to_string());
                        }
                    }
                    i += 2;
                }
                other => {
                    return Err(format!("unrecognized add job keyword '{other}'"));
                }
            }
        }
        return Ok(VoiceAction::AddJob {
            id,
            risk,
            areas,
            depends_on,
        });
    }

    if lower.len() == 3 && (lower[0] == "ready" || lower[0] == "start") && lower[1] == "job" {
        let id = tokens[2].clone();
        validate_job_id(&id)?;
        return Ok(VoiceAction::ReadyJob { id });
    }

    if lower.len() >= 3 && lower[0] == "approve" && lower[1] == "plan" {
        let id = tokens[2].clone();
        validate_job_id(&id)?;
        let note = if tokens.len() > 3 {
            tokens[3..].join(" ")
        } else {
            "Approved via voice".to_string()
        };
        return Ok(VoiceAction::ApprovePlan { id, note });
    }

    if lower.len() >= 3 && lower[0] == "request" && (lower[1] == "change" || lower[1] == "changes") {
        let (idx, id) = if lower.get(2).map(String::as_str) == Some("plan") && tokens.len() >= 4 {
            (3, tokens[3].clone())
        } else {
            (2, tokens[2].clone())
        };
        validate_job_id(&id)?;
        let note = if tokens.len() > idx + 1 {
            tokens[idx + 1..].join(" ")
        } else {
            "Changes requested via voice".to_string()
        };
        return Ok(VoiceAction::RequestChange { id, note });
    }

    if lower.len() >= 2 && lower[0] == "promote" && (lower[1] == "jobs" || lower[1] == "board") {
        return Ok(VoiceAction::PromoteJobs);
    }

    if lower.len() >= 2 && (lower[0] == "run" || lower[0] == "check") && lower[1] == "health" {
        return Ok(VoiceAction::CheckHealth);
    }

    Err(format!("unsupported voice command: '{trimmed}'"))
}

pub fn create_job_on_board(
    repo: &Path,
    id: &str,
    risk: Option<&str>,
    areas: Vec<String>,
    depends_on: Vec<String>,
    manual: bool,
    second_yes: bool,
) -> Result<Value, String> {
    if !repo.join(".reins").join("board").join("board.json").is_file() {
        init_board(repo)?;
    }
    let job = add_job(repo, id, risk, areas, depends_on, manual, second_yes)?;
    Ok(job.to_value())
}

fn json_error(status: u16, reason: &str, message: &str) -> (u16, String, String, Vec<u8>) {
    let mut map = BTreeMap::new();
    map.insert("ok".to_string(), Value::Bool(false));
    map.insert("error".to_string(), Value::Str(message.to_string()));
    (
        status,
        reason.to_string(),
        "application/json; charset=utf-8".to_string(),
        Value::Object(map).to_pretty_string().into_bytes(),
    )
}

fn json_ok(status: u16, reason: &str, value: Value) -> (u16, String, String, Vec<u8>) {
    (
        status,
        reason.to_string(),
        "application/json; charset=utf-8".to_string(),
        value.to_pretty_string().into_bytes(),
    )
}

fn write_http_response(
    stream: &mut TcpStream,
    status: u16,
    reason: &str,
    content_type: &str,
    extra_headers: &[(&str, String)],
    body: &[u8],
    content_len_override: Option<u64>,
) {
    let len = content_len_override.unwrap_or(body.len() as u64);
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {len}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n"
    );
    for (k, v) in extra_headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    let _ = stream.write_all(head.as_bytes());
    if !body.is_empty() {
        let _ = stream.write_all(body);
    }
    let _ = stream.flush();
}

struct ParsedRequest {
    method: String,
    target: String,
    headers: BTreeMap<String, String>,
    body: Vec<u8>,
}

enum ReadError {
    BadRequest(String),
    HeaderTooLarge,
    PayloadTooLarge,
    NotImplemented(String),
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn read_http_request<R: Read>(stream: &mut R) -> Result<ParsedRequest, ReadError> {
    let mut buf = Vec::with_capacity(2048);
    let mut chunk = [0u8; 2048];
    let header_end = loop {
        if let Some(pos) = find_header_end(&buf) {
            break pos;
        }
        if buf.len() >= MAX_HEADER_BYTES {
            return Err(ReadError::HeaderTooLarge);
        }
        let n = stream
            .read(&mut chunk)
            .map_err(|e| ReadError::BadRequest(format!("read request: {e}")))?;
        if n == 0 {
            return Err(ReadError::BadRequest("unexpected EOF reading headers".to_string()));
        }
        buf.extend_from_slice(&chunk[..n]);
        if buf.len() > MAX_HEADER_BYTES && find_header_end(&buf).is_none() {
            return Err(ReadError::HeaderTooLarge);
        }
    };

    let head_str = std::str::from_utf8(&buf[..header_end])
        .map_err(|_| ReadError::BadRequest("non-utf8 headers".to_string()))?;
    let mut lines = head_str.split("\r\n");
    let req_line = lines
        .next()
        .ok_or_else(|| ReadError::BadRequest("missing request line".to_string()))?;
    let mut parts = req_line.split_whitespace();
    let method = parts
        .next()
        .ok_or_else(|| ReadError::BadRequest("missing method".to_string()))?
        .to_ascii_uppercase();
    let target = parts
        .next()
        .ok_or_else(|| ReadError::BadRequest("missing target".to_string()))?
        .to_string();
    let version = parts
        .next()
        .ok_or_else(|| ReadError::BadRequest("missing version".to_string()))?;
    if !version.starts_with("HTTP/1.") {
        return Err(ReadError::BadRequest("unsupported http version".to_string()));
    }

    let mut headers = BTreeMap::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let Some((k, v)) = line.split_once(':') else {
            return Err(ReadError::BadRequest("malformed header line".to_string()));
        };
        headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
    }

    if let Some(te) = headers.get("transfer-encoding") {
        if te.to_ascii_lowercase().contains("chunked") {
            return Err(ReadError::NotImplemented(
                "chunked transfer-encoding not supported".to_string(),
            ));
        }
    }

    let content_len = match headers.get("content-length") {
        Some(raw) => {
            let n = raw
                .parse::<usize>()
                .map_err(|_| ReadError::BadRequest("invalid content-length".to_string()))?;
            if n > MAX_BODY_BYTES {
                return Err(ReadError::PayloadTooLarge);
            }
            n
        }
        None => 0,
    };

    let already = buf[header_end + 4..].to_vec();
    let mut body = Vec::with_capacity(content_len);
    if already.len() >= content_len {
        body.extend_from_slice(&already[..content_len]);
    } else {
        body.extend_from_slice(&already);
        let mut remaining = content_len - already.len();
        let mut tmp = vec![0u8; remaining.min(8192)];
        while remaining > 0 {
            let to_read = remaining.min(tmp.len());
            let n = stream
                .read(&mut tmp[..to_read])
                .map_err(|e| ReadError::BadRequest(format!("read body: {e}")))?;
            if n == 0 {
                return Err(ReadError::BadRequest("truncated request body".to_string()));
            }
            body.extend_from_slice(&tmp[..n]);
            remaining -= n;
        }
    }

    Ok(ParsedRequest {
        method,
        target,
        headers,
        body,
    })
}

fn split_target(target: &str) -> (&str, Option<&str>) {
    match target.split_once('?') {
        Some((path, query)) => (path, Some(query)),
        None => (target, None),
    }
}

fn query_param<'a>(query: Option<&'a str>, key: &str) -> Option<&'a str> {
    let q = query?;
    for pair in q.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == key {
                return Some(v);
            }
        }
    }
    None
}

fn canonical_child_file(canon_root: &Path, path: &Path) -> Option<PathBuf> {
    if !path.is_file() {
        return None;
    }
    let canon = fs::canonicalize(path).ok()?;
    if canon.starts_with(canon_root) {
        Some(canon)
    } else {
        None
    }
}

fn read_state_files(repo: &Path) -> BTreeMap<String, Value> {
    let mut states = BTreeMap::new();
    let state_dir = repo.join(".reins").join("state");
    let Ok(canon_state) = fs::canonicalize(&state_dir) else {
        return states;
    };
    let Ok(entries) = fs::read_dir(&canon_state) else {
        return states;
    };
    let mut files: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    files.sort();
    for p in files {
        if p.extension().and_then(|s| s.to_str()) != Some("json") {
            continue;
        }
        let Some(safe) = canonical_child_file(&canon_state, &p) else {
            continue;
        };
        let Some(stem) = p.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        let Ok(text) = fs::read_to_string(&safe) else {
            continue;
        };
        if let Ok(val) = json::parse(&text) {
            states.insert(stem.to_string(), val);
        }
    }
    states
}

fn handle_get_jobs(repo: &Path) -> (u16, String, String, Vec<u8>) {
    let canon_repo = fs::canonicalize(repo).unwrap_or_else(|_| repo.to_path_buf());
    let jobs = match load_board(repo) {
        Ok(b) => {
            let waits: Vec<Vec<String>> = b.jobs.iter().map(|j| b.waiting_reasons(j)).collect();
            b.jobs.into_iter().zip(waits)
            .map(|(j, waiting)| {
                let stop = crate::job_page::stop_info(&canon_repo, &j);
                let readiness = if j.status == "verified" { Some(crate::merge_queue::merge_readiness(repo, &j.id)) } else { None };
                let can_merge = matches!(readiness, Some(Ok(())));
                let merge_why = match readiness {
                    Some(Err(why)) => why,
                    _ => String::new(),
                };
                match j.to_value() {
                    Value::Object(mut m) => {
                        m.insert("can_merge".to_string(), Value::Bool(can_merge));
                        m.insert("merge_why".to_string(), Value::Str(merge_why));
                        m.insert("stop".to_string(), stop);
                        let shown = if j.areas.iter().any(|a| crate::merge_queue::is_safety_path(a)) { "high".to_string() } else { j.risk.clone() };
                        m.insert("shown_risk".to_string(), Value::Str(shown));
                        m.insert("waiting".to_string(), Value::Array(waiting.into_iter().map(Value::Str).collect()));
                        Value::Object(m)
                    }
                    other => other,
                }
            })
            .collect()
        }
        Err(_) => Vec::new(),
    };
    let speeds = load_speeds(repo).unwrap_or_default().to_value();
    let states = read_state_files(repo);
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("jobs".to_string(), Value::Array(jobs));
    root.insert("speeds".to_string(), speeds);
    root.insert("states".to_string(), Value::Object(states));
    json_ok(200, "OK", Value::Object(root))
}

fn parse_string_list(obj: &Value, key: &str) -> Vec<String> {
    obj.get(key)
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|x| x.as_str().map(|s| s.trim().to_string()))
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

fn handle_post_jobs(repo: &Path, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let Ok(text) = std::str::from_utf8(body) else {
        return json_error(400, "Bad Request", "request body must be utf-8 json");
    };
    let val = match json::parse(text) {
        Ok(v) => v,
        Err(e) => return json_error(400, "Bad Request", &format!("invalid json: {e}")),
    };
    let Some(id) = val.get("id").and_then(|v| v.as_str()).map(str::trim) else {
        return json_error(400, "Bad Request", "missing string field 'id'");
    };
    let risk = val.get("risk").and_then(|v| v.as_str());
    let areas = parse_string_list(&val, "areas");
    let depends_on = parse_string_list(&val, "depends_on");
    let manual = val.get("manual").and_then(|v| v.as_bool()).unwrap_or(false);
    if val.get("second_yes").and_then(|v| v.as_bool()) == Some(true) {
        return json_error(
            403,
            "Forbidden",
            "second_yes is terminal-only (use reins-board CLI)",
        );
    }
    match create_job_on_board(repo, id, risk, areas, depends_on, manual, false) {
        Ok(job_val) => {
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("job".to_string(), job_val);
            json_ok(200, "OK", Value::Object(root))
        }
        Err(e) => json_error(400, "Bad Request", &e),
    }
}

/// The generic transition route and voice: a parked job never goes to ready here. It restarts only through Try again, which checks the stop sign.
fn app_transition_job(
    repo: &Path,
    id: &str,
    new_status: &str,
    commit: Option<&str>,
    note: Option<&str>,
) -> Result<Value, (u16, String)> {
    app_transition_job_from(repo, id, new_status, commit, note, false)
}

/// `after_approval` is true only for Approve: a parked job may go ready then, unless the autopilot stopped it and the stop is not one the app may restart.
fn app_transition_job_from(
    repo: &Path,
    id: &str,
    new_status: &str,
    commit: Option<&str>,
    note: Option<&str>,
    after_approval: bool,
) -> Result<Value, (u16, String)> {
    if !matches!(new_status, "ready" | "parked") {
        return Err((
            409,
            format!("app only allows transitions to 'ready' or 'parked', not '{new_status}'"),
        ));
    }
    let board = load_board(repo).map_err(|e| (400, e))?;
    let cur = board
        .jobs
        .iter()
        .find(|j| j.id == id)
        .ok_or_else(|| (404, format!("job '{id}' not found on board")))?;
    if new_status == "ready"
        && cur.note == WAITING_FOR_PLAN
        && !repo.join("plans").join(id).join("plan.md").is_file()
    {
        return Err((409, format!("job '{id}' is waiting for its plan")));
    }
    if cur.status == "parked" && new_status == "ready" {
        if !after_approval {
            return Err((409, format!("job '{id}' is parked. Use Try again on its page to restart it.")));
        }
        if !crate::job_page::retry_allowed_for(repo, id) {
            return Err((409, ONLY_YOU_MESSAGE.to_string()));
        }
    }
    let legal = match cur.status.as_str() {
        "inbox" => matches!(new_status, "ready" | "parked"),
        "parked" => new_status == "ready",
        "ready" => new_status == "parked",
        "paused" => matches!(new_status, "ready" | "parked"),
        _ => false,
    };
    if !legal {
        return Err((
            409,
            format!("illegal transition from '{}' to '{}'", cur.status, new_status),
        ));
    }
    let job = transition_job(repo, id, new_status, commit, note).map_err(|e| (400, e))?;
    Ok(job.to_value())
}

fn handle_transition_job(
    repo: &Path,
    raw_id: &str,
    body: &[u8],
) -> (u16, String, String, Vec<u8>) {
    let id = match decode_percent_segment(raw_id) {
        Ok(id) => id,
        Err(e) => return json_error(400, "Bad Request", &e),
    };
    let Ok(text) = std::str::from_utf8(body) else {
        return json_error(400, "Bad Request", "request body must be utf-8 json");
    };
    let val = match json::parse(text) {
        Ok(v) => v,
        Err(e) => return json_error(400, "Bad Request", &format!("invalid json: {e}")),
    };
    let Some(status) = val.get("status").and_then(|v| v.as_str()) else {
        return json_error(400, "Bad Request", "missing field 'status'");
    };
    let commit = val.get("commit").and_then(|v| v.as_str());
    let note = val.get("note").and_then(|v| v.as_str());
    match app_transition_job(repo, &id, status, commit, note) {
        Ok(job_val) => {
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("job".to_string(), job_val);
            json_ok(200, "OK", Value::Object(root))
        }
        Err((404, e)) => json_error(404, "Not Found", &e),
        Err((409, e)) => json_error(409, "Conflict", &e),
        Err((_, e)) => json_error(400, "Bad Request", &e),
    }
}

fn handle_promote_jobs(repo: &Path) -> (u16, String, String, Vec<u8>) {
    match promote_jobs(repo) {
        Ok(promoted) => {
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert(
                "promoted".to_string(),
                Value::Array(promoted.into_iter().map(Value::Str).collect()),
            );
            json_ok(200, "OK", Value::Object(root))
        }
        Err(e) => json_error(400, "Bad Request", &e),
    }
}

fn handle_dispatch_jobs(repo: &Path, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    if DISPATCH_ACTIVE
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return json_error(409, "Conflict", "dispatch already running");
    }
    let mut workers = 1usize;
    let mut tool: Option<String> = None;
    let mut only_job: Option<String> = None;
    if !body.is_empty() {
        if let Ok(text) = std::str::from_utf8(body) {
            if let Ok(val) = json::parse(text) {
                if let Some(w) = val.get("max_workers").and_then(|v| v.as_i64()) {
                    workers = (w.clamp(1, 8)) as usize;
                }
                tool = val.get("tool").and_then(|v| v.as_str()).map(str::to_string);
                only_job = val.get("job").and_then(|v| v.as_str()).map(str::to_string);
            }
        }
    }
    if let Some(id) = &only_job {
        if let Err(e) = crate::board::validate_job_id(id) {
            DISPATCH_ACTIVE.store(false, Ordering::SeqCst);
            return json_error(400, "Bad Request", &e);
        }
    }
    let repo_clone = repo.to_path_buf();
    thread::spawn(move || {
        let _guard = DispatchGuard;
        let _ = dispatch_job(&repo_clone, workers, tool.as_deref(), only_job.as_deref());
    });
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("started".to_string(), Value::Bool(true));
    root.insert("max_workers".to_string(), Value::Int(workers as i64));
    json_ok(202, "Accepted", Value::Object(root))
}

fn pid_is_alive(pid: i64) -> bool {
    if pid <= 1 || pid > i32::MAX as i64 {
        return false;
    }
    let rc = unsafe { kill(pid as i32, 0) };
    if rc == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() == Some(1)
}

fn collect_read_only_health(repo: &Path) -> Value {
    let board = load_board(repo).unwrap_or_default();
    let now = now_epoch();
    let mut active_jobs = Vec::new();
    let mut stale_jobs = Vec::new();
    for j in board.jobs.iter().filter(|j| {
        matches!(
            j.status.as_str(),
            "claimed" | "building" | "checking" | "review"
        )
    }) {
        let hb_path = repo
            .join(".reins")
            .join("runtime")
            .join(&j.id)
            .join("heartbeat.json");
        let hb_val = fs::read_to_string(&hb_path)
            .ok()
            .and_then(|t| json::parse(&t).ok());
        let (pid, stage, hb_epoch) = match &hb_val {
            Some(v) => (
                v.get("pid").and_then(|x| x.as_i64()).unwrap_or(0),
                v.get("stage")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_string(),
                v.get("updated_at")
                    .and_then(|x| x.as_str())
                    .and_then(parse_iso_utc_epoch)
                    .unwrap_or(0),
            ),
            None => (0, String::new(), j.updated_at),
        };
        if matches!(stage.as_str(), "verified" | "stopped") {
            continue;
        }
        let (alive, stale) = if hb_val.is_some() {
            let pid_alive = pid_is_alive(pid);
            let fresh = hb_epoch > 0 && now.saturating_sub(hb_epoch) <= 600;
            (pid_alive, !(pid_alive && fresh))
        } else {
            let fresh = now.saturating_sub(j.updated_at) <= 600;
            (fresh, !fresh)
        };
        let mut entry = BTreeMap::new();
        entry.insert("id".to_string(), Value::Str(j.id.clone()));
        entry.insert("status".to_string(), Value::Str(j.status.clone()));
        entry.insert(
            "owner".to_string(),
            j.owner.clone().map(Value::Str).unwrap_or(Value::Null),
        );
        entry.insert("stage".to_string(), Value::Str(stage));
        entry.insert("alive".to_string(), Value::Bool(alive));
        entry.insert("stale".to_string(), Value::Bool(stale));
        if stale {
            stale_jobs.push(Value::Str(j.id.clone()));
        }
        active_jobs.push(Value::Object(entry));
    }

    let states: Vec<Value> = read_state_files(repo).into_values().collect();
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(stale_jobs.is_empty()));
    root.insert("active_jobs".to_string(), Value::Array(active_jobs));
    root.insert("stale_jobs".to_string(), Value::Array(stale_jobs));
    root.insert("states".to_string(), Value::Array(states));
    Value::Object(root)
}

fn handle_get_settings(repo: &Path) -> (u16, String, String, Vec<u8>) {
    let home = std::env::var("HOME").map(PathBuf::from).unwrap_or_default();
    let local_clock = std::process::Command::new("date").arg("+%H:%M").output().ok().and_then(|o| String::from_utf8(o.stdout).ok()).unwrap_or_default();
    let mut parts = local_clock.trim().split(':').filter_map(|p| p.parse::<u32>().ok());
    let now = (parts.next().unwrap_or(0), parts.next().unwrap_or(0));
    json_ok(200, "OK", crate::settings::settings_view(repo, &home, now))
}

fn handle_get_health(repo: &Path) -> (u16, String, String, Vec<u8>) {
    json_ok(200, "OK", collect_read_only_health(repo))
}

fn handle_post_health(repo: &Path, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let mut stale_seconds: u64 = 600;
    if !body.is_empty() {
        if let Ok(text) = std::str::from_utf8(body) {
            if let Ok(val) = json::parse(text) {
                if let Some(s) = val.get("stale_seconds").and_then(|v| v.as_i64()) {
                    if s > 0 {
                        stale_seconds = s as u64;
                    }
                }
            }
        }
    }
    match run_health(repo, stale_seconds) {
        Ok(res) => json_ok(200, "OK", res),
        Err(e) => json_error(500, "Internal Server Error", &e),
    }
}

fn extract_section(md: &str, heading: &str) -> String {
    let target = format!("## {heading}");
    let mut in_sec = false;
    let mut out = Vec::new();
    for line in md.lines() {
        let trimmed = line.trim();
        if trimmed == target {
            in_sec = true;
            continue;
        }
        if in_sec {
            if trimmed.starts_with("## ") {
                break;
            }
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
        }
    }
    out.join(" ")
}

fn resolve_plan_dir(repo: &Path, id: &str) -> Result<PathBuf, String> {
    validate_job_id(id)?;
    let plans_root = repo.join("plans");
    let canon_plans =
        fs::canonicalize(&plans_root).map_err(|_| "unknown plan".to_string())?;
    let plan_dir = plans_root.join(id);
    if !plan_dir.is_dir() {
        return Err("unknown plan".to_string());
    }
    let canon_dir = fs::canonicalize(&plan_dir).map_err(|_| "unknown plan".to_string())?;
    if !canon_dir.starts_with(&canon_plans) {
        return Err("plan dir escapes plans/".to_string());
    }
    Ok(canon_dir)
}

fn resolve_plan_svg_path(repo: &Path, id: &str) -> Result<Option<PathBuf>, String> {
    let canon_dir = resolve_plan_dir(repo, id)?;
    for rel in [Path::new("tla-out").join("picture.svg"), PathBuf::from("picture.svg")] {
        let candidate = canon_dir.join(rel);
        if candidate.is_file() {
            let canon_file = fs::canonicalize(&candidate).map_err(|e| format!("bad svg: {e}"))?;
            if !canon_file.starts_with(&canon_dir) {
                return Err("svg path escapes plan dir".to_string());
            }
            return Ok(Some(canon_file));
        }
    }
    Ok(None)
}

fn read_plan_decision(plan_dir: &Path) -> (String, String, u64) {
    let Some(p) = canonical_child_file(plan_dir, &plan_dir.join("decision.json")) else {
        return ("pending".to_string(), String::new(), 0);
    };
    let Ok(text) = fs::read_to_string(&p) else {
        return ("pending".to_string(), String::new(), 0);
    };
    let Ok(val) = json::parse(&text) else {
        return ("pending".to_string(), String::new(), 0);
    };
    let dec = val
        .get("decision")
        .and_then(|v| v.as_str())
        .unwrap_or("pending")
        .to_string();
    let note = val
        .get("note")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let updated = val
        .get("updated_at")
        .and_then(|v| v.as_i64())
        .unwrap_or(0)
        .max(0) as u64;
    (dec, note, updated)
}

pub fn record_plan_decision(
    repo: &Path,
    id: &str,
    decision: &str,
    note: &str,
) -> Result<Value, String> {
    let canon_dir = resolve_plan_dir(repo, id)?;
    let Some(plan_file) = canonical_child_file(&canon_dir, &canon_dir.join("plan.md")) else {
        return Err(format!("plan '{id}' not found"));
    };
    let dec_path = canon_dir.join("decision.json");
    if dec_path.exists() && canonical_child_file(&canon_dir, &dec_path).is_none() {
        return Err("decision.json escapes plan dir".to_string());
    }
    let mut locked = false;
    let lock_file = repo.join(".reins").join("locks").join(format!("{id}.json"));
    let lock_existed = lock_file.exists();
    let previous_decision = fs::read(&dec_path).ok();
    if decision == "approved" {
        if crate::captain::is_running(id) {
            return Err("The plan is still being written, so it can't be approved yet.".to_string());
        }
        crate::captain::plan_check(repo, &plan_file).map_err(|reason| format!("plan check failed: {reason}"))?;
        let lock_job = crate::captain::trusted_skills()?.join("gates").join("lock-job");
        if !lock_job.is_file() {
            return Err("lock-job is missing, so the plan can't be locked. Nothing was approved.".to_string());
        }
        if load_board(repo).is_err() {
            return Err("the board can't be read, so nothing was approved".to_string());
        }
        let parked = load_board(repo).ok().and_then(|b| b.find(id).map(|j| j.status == "parked")).unwrap_or(false);
        if parked && !crate::job_page::retry_allowed_for(repo, id) {
            return Err(ONLY_YOU_PREFIX.to_string());
        }
        {
            let mut cmd = Command::new("python3");
            if !human_yes_env(&mut cmd, HumanYes::ApprovePlan { plan_is_plain: plan_is_plain(repo, id) }) {
                return Err(ONLY_YOU_PREFIX.to_string());
            }
            cmd.arg(&lock_job)
                .env("REINS_MAIN", repo)
                .args(["--job", id, "--repo"])
                .arg(repo)
                .arg(&plan_file);
            let res = cmd.output().map_err(|e| format!("spawn lock-job: {e}"))?;
            let rc = res.status.code().unwrap_or(1);
            let out = format!("{}{}", String::from_utf8_lossy(&res.stdout), String::from_utf8_lossy(&res.stderr));
            if rc != 0 || !lock_file.is_file() {
                if !lock_existed {
                    let _ = fs::remove_file(&lock_file);
                }
                return Err(format!("lock-job failed (exit {rc}): {}", out.trim()));
            }
            locked = true;
        }
    }
    let undo = |dec_path: &Path| {
        match &previous_decision {
            Some(bytes) => {
                let _ = atomic_write(dec_path, bytes);
            }
            None => {
                let _ = fs::remove_file(dec_path);
            }
        }
        if locked && !lock_existed {
            let _ = fs::remove_file(&lock_file);
        }
    };
    let mut map = BTreeMap::new();
    map.insert("plan".to_string(), Value::Str(id.to_string()));
    map.insert("decision".to_string(), Value::Str(decision.to_string()));
    map.insert("note".to_string(), Value::Str(note.to_string()));
    map.insert("locked".to_string(), Value::Bool(locked));
    map.insert("updated_at".to_string(), Value::Int(now_epoch() as i64));
    let obj = Value::Object(map);
    if let Err(e) = atomic_write(&dec_path, obj.to_pretty_string().as_bytes()) {
        undo(&dec_path);
        return Err(e);
    }
    if decision == "approved" {
        let waiting = load_board(repo).ok().and_then(|b| b.find(id).map(|j| matches!(j.status.as_str(), "inbox" | "parked" | "paused")));
        if waiting == Some(true) {
            if let Err((_, e)) = app_transition_job_from(repo, id, "ready", None, Some("plan approved"), true) {
                undo(&dec_path);
                return Err(e);
            }
        }
    }
    Ok(obj)
}

fn handle_get_plans(repo: &Path) -> (u16, String, String, Vec<u8>) {
    let mut items = Vec::new();
    let plans_lang = crate::lang::languages(repo).plans;
    let plans_dir = repo.join("plans");
    if let Ok(canon_plans) = fs::canonicalize(&plans_dir) {
        if let Ok(entries) = fs::read_dir(&canon_plans) {
            let mut dirs: Vec<PathBuf> = entries
                .flatten()
                .map(|e| e.path())
                .filter(|p| p.is_dir())
                .collect();
            dirs.sort();
            for dir in dirs {
                let Some(id) = dir.file_name().and_then(|s| s.to_str()) else {
                    continue;
                };
                if validate_job_id(id).is_err() {
                    continue;
                }
                let Ok(canon_dir) = fs::canonicalize(&dir) else {
                    continue;
                };
                if !canon_dir.starts_with(&canon_plans) {
                    continue;
                }
                let Some(plan_file) = canonical_child_file(&canon_dir, &canon_dir.join("plan.md"))
                else {
                    continue;
                };
                let md = fs::read_to_string(&plan_file).unwrap_or_default();
                let title = md
                    .lines()
                    .find(|l| l.starts_with("# "))
                    .map(|l| l.trim_start_matches("# ").trim().to_string())
                    .unwrap_or_else(|| id.to_string());
                let ask = extract_section(&md, "Ask");
                let risk = extract_section(&md, "Risk");
                let areas = extract_section(&md, "Areas it touches");
                let has_svg = resolve_plan_svg_path(repo, id).ok().flatten().is_some();
                let (decision, note, updated_at) = read_plan_decision(&canon_dir);
                let mut m = BTreeMap::new();
                m.insert("id".to_string(), Value::Str(id.to_string()));
                m.insert("title".to_string(), Value::Str(title));
                m.insert("ask".to_string(), Value::Str(ask));
                m.insert("risk".to_string(), Value::Str(risk));
                m.insert("areas".to_string(), Value::Str(areas));
                m.insert("has_svg".to_string(), Value::Bool(has_svg));
                let approved = decision == "approved";
                m.insert("decision".to_string(), Value::Str(decision));
                m.insert("note".to_string(), Value::Str(note));
                m.insert("updated_at".to_string(), Value::Int(updated_at as i64));
                m.insert("captain".to_string(), crate::captain::status(repo, id));
                if !approved {
                    let mut chk = BTreeMap::new();
                    match crate::captain::plan_check(repo, &plan_file) {
                        Ok(()) => chk.insert("ok".to_string(), Value::Bool(true)),
                        Err(reason) => {
                            chk.insert("reason".to_string(), Value::Str(reason));
                            chk.insert("ok".to_string(), Value::Bool(false))
                        }
                    };
                    m.insert("check".to_string(), Value::Object(chk));
                }
                if let Some(t) = plans_lang.as_deref().and_then(|code| {
                    crate::lang::translation_value(&md, &canon_dir, code, &["Ask", "Risk", "Areas it touches"])
                }) {
                    m.insert("translation".to_string(), t);
                }
                items.push(Value::Object(m));
            }
        }
    }
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("plans".to_string(), Value::Array(items));
    json_ok(200, "OK", Value::Object(root))
}

fn parse_ask_body(body: &[u8]) -> Result<Value, (u16, String, String, Vec<u8>)> {
    let text = std::str::from_utf8(body)
        .map_err(|_| json_error(400, "Bad Request", "request body must be utf-8 json"))?;
    json::parse(text).map_err(|e| json_error(400, "Bad Request", &format!("invalid json: {e}")))
}

fn read_ask_request(
    repo: &Path,
    val: &Value,
) -> Result<(String, Options, Reading), (u16, String, String, Vec<u8>)> {
    let raw = val.get("text").and_then(|v| v.as_str()).unwrap_or("");
    let text = check_ask_text(raw).map_err(|e| json_error(400, "Bad Request", &e))?;
    let opts = Options::from_value(val.get("options"))
        .map_err(|e| json_error(400, "Bad Request", &e))?;
    let board = load_board(repo).ok();
    let reading = read_ask(text, board.as_ref());
    Ok((text.to_string(), opts, reading))
}

fn ask_payload(reading: &Reading, opts: &Options) -> BTreeMap<String, Value> {
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("reading".to_string(), reading.to_value());
    root.insert("resolved".to_string(), resolve(reading, opts).to_value());
    root.insert(
        "recipe".to_string(),
        Value::Array(recipe(reading, opts).iter().map(RecipeStep::to_value).collect()),
    );
    root
}

fn handle_read_ask(repo: &Path, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let val = match parse_ask_body(body) {
        Ok(v) => v,
        Err(e) => return e,
    };
    match read_ask_request(repo, &val) {
        Ok((_, opts, reading)) => json_ok(200, "OK", Value::Object(ask_payload(&reading, &opts))),
        Err(e) => e,
    }
}

fn percent_decode(raw: &str) -> Option<String> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => out.push(b' '),
            b'%' => {
                let hex = raw.get(i + 1..i + 3)?;
                out.push(u8::from_str_radix(hex, 16).ok()?);
                i += 2;
            }
            b => out.push(b),
        }
        i += 1;
    }
    String::from_utf8(out).ok()
}

fn handle_get_recipe(repo: &Path, query: Option<&str>) -> (u16, String, String, Vec<u8>) {
    let bad = |msg: &str| json_error(400, "Bad Request", msg);
    let Some(ask) = query_param(query, "ask").and_then(percent_decode) else {
        return bad("the ask is empty");
    };
    let text = match check_ask_text(&ask) {
        Ok(t) => t,
        Err(e) => return bad(&e),
    };
    let mut chosen = BTreeMap::new();
    for (key, _) in OPTION_CHOICES {
        if let Some(raw) = query_param(query, key) {
            let Some(val) = percent_decode(raw) else { return bad(&format!("option '{key}' is not valid text")) };
            chosen.insert(key.to_string(), Value::Str(val));
        }
    }
    let opts = match Options::from_value(Some(&Value::Object(chosen))) {
        Ok(o) => o,
        Err(e) => return bad(&e),
    };
    let reading = read_ask(text, load_board(repo).ok().as_ref());
    let mut root = ask_payload(&reading, &opts);
    root.insert("options".to_string(), opts.to_value());
    json_ok(200, "OK", Value::Object(root))
}

const MAX_ASK_ID_TRIES: usize = 100;

fn claim_ask_dir(repo: &Path, text: &str) -> Result<(String, PathBuf), String> {
    fs::create_dir_all(repo.join("plans")).map_err(|e| format!("can't make plans/: {e}"))?;
    let canon_repo = fs::canonicalize(repo).map_err(|e| format!("can't read the repo: {e}"))?;
    let plans_root = fs::canonicalize(repo.join("plans")).map_err(|e| format!("can't read plans/: {e}"))?;
    if plans_root != canon_repo.join("plans") {
        return Err("plans/ leads outside the repo".to_string());
    }
    let board = load_board(repo).ok();
    let base = ask_id_base(text);
    for n in 1..=MAX_ASK_ID_TRIES {
        let id = if n == 1 { base.clone() } else { format!("{base}-{n}") };
        validate_job_id(&id)?;
        if board.as_ref().and_then(|b| b.find(&id)).is_some() {
            continue;
        }
        let dir = plans_root.join(&id);
        match fs::create_dir(&dir) {
            Ok(()) => return Ok((id, dir)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(format!("can't make plans/{id}: {e}")),
        }
    }
    Err("too many asks with the same words".to_string())
}

pub const ASK_SOURCES: &[&str] = &["app", "phone", "bug", "upkeep"];

pub struct RecordedAsk {
    pub id: String,
    pub job: crate::board::Job,
    pub reading: Reading,
}

pub fn record_ask(
    repo: &Path,
    raw_text: &str,
    opts: &Options,
    source: &str,
) -> Result<RecordedAsk, (u16, String)> {
    if !ASK_SOURCES.contains(&source) {
        return Err((400, format!("unknown ask source: {source}")));
    }
    let text = check_ask_text(raw_text).map_err(|e| (400, e))?.to_string();
    let reading = read_ask(&text, load_board(repo).ok().as_ref());
    if reading.humans_only {
        return Err((403, "this ask changes tripwires: only humans change these, by hand".to_string()));
    }
    if !repo.join(".reins").join("board").join("board.json").is_file() {
        init_board(repo).map_err(|e| (500, e))?;
    }
    let (id, dir) = claim_ask_dir(repo, &text).map_err(|e| (409, e))?;
    let mut record = BTreeMap::new();
    record.insert("id".to_string(), Value::Str(id.clone()));
    record.insert("text".to_string(), Value::Str(text));
    record.insert("source".to_string(), Value::Str(source.to_string()));
    record.insert("options".to_string(), opts.to_value());
    record.insert("reading".to_string(), reading.to_value());
    record.insert("asked_at".to_string(), Value::Int(now_epoch() as i64));
    let record = Value::Object(record);
    if let Err(e) = atomic_write(&dir.join("ask.json"), record.to_pretty_string().as_bytes()) {
        let _ = fs::remove_dir(&dir);
        return Err((500, e));
    }
    match add_ask_job(repo, &id, &reading.risk, reading.areas.clone()) {
        Ok(job) => Ok(RecordedAsk { id, job, reading }),
        Err(e) => {
            let _ = fs::remove_file(dir.join("ask.json"));
            let _ = fs::remove_dir(&dir);
            Err((409, e))
        }
    }
}

fn status_reason(code: u16) -> &'static str {
    match code {
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        _ => "Internal Server Error",
    }
}

fn handle_post_ask(repo: &Path, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let val = match parse_ask_body(body) {
        Ok(v) => v,
        Err(e) => return e,
    };
    let raw = val.get("text").and_then(|v| v.as_str()).unwrap_or("");
    let opts = match Options::from_value(val.get("options")) {
        Ok(o) => o,
        Err(e) => return json_error(400, "Bad Request", &e),
    };
    let recorded = match record_ask(repo, raw, &opts, "app") {
        Ok(r) => r,
        Err((code, msg)) => return json_error(code, status_reason(code), &msg),
    };
    let mut root = ask_payload(&recorded.reading, &opts);
    root.insert("id".to_string(), Value::Str(recorded.id));
    root.insert("job".to_string(), recorded.job.to_value());
    json_ok(200, "OK", Value::Object(root))
}

fn handle_get_asks(repo: &Path) -> (u16, String, String, Vec<u8>) {
    let mut items = Vec::new();
    if let Ok(canon_plans) = fs::canonicalize(repo.join("plans")) {
        let mut dirs: Vec<PathBuf> = fs::read_dir(&canon_plans)
            .map(|rd| rd.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect())
            .unwrap_or_default();
        dirs.sort();
        for dir in dirs {
            let Some(id) = dir.file_name().and_then(|s| s.to_str()) else { continue };
            if validate_job_id(id).is_err() || dir.join("plan.md").exists() {
                continue;
            }
            let Some(ask_file) = canonical_child_file(&canon_plans, &dir.join("ask.json")) else {
                continue;
            };
            let Ok(val) = fs::read_to_string(&ask_file).map_err(|_| ()).and_then(|s| json::parse(&s).map_err(|_| ())) else {
                continue;
            };
            let mut m = BTreeMap::new();
            m.insert("id".to_string(), Value::Str(id.to_string()));
            for key in ["text", "reading", "options", "asked_at", "source"] {
                m.insert(key.to_string(), val.get(key).cloned().unwrap_or(Value::Null));
            }
            m.insert("captain".to_string(), crate::captain::status(repo, id));
            items.push(Value::Object(m));
        }
    }
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("asks".to_string(), Value::Array(items));
    json_ok(200, "OK", Value::Object(root))
}

fn handle_write_plan(repo: &Path, raw_id: &str, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let id = match decode_percent_segment(raw_id) {
        Ok(id) => id,
        Err(e) => return json_error(400, "Bad Request", &e),
    };
    let val = if body.is_empty() { Value::Null } else { match parse_ask_body(body) { Ok(v) => v, Err(e) => return e } };
    let before = crate::captain::status(repo, &id);
    let tool = val.get("tool").and_then(|v| v.as_str()).or_else(|| before.get("tool").and_then(|v| v.as_str())).unwrap_or("claude").to_string();
    let note = val.get("note").and_then(|v| v.as_str()).unwrap_or("").chars().take(2000).collect::<String>();
    match crate::captain::start(repo, crate::captain::StartRequest { id: &id, tool: &tool, note: &note }) {
        Ok(v) => json_ok(200, "OK", v),
        Err((code, msg)) => json_error(code, status_reason(code), &msg),
    }
}

fn handle_get_plan_svg(repo: &Path, raw_id: &str) -> (u16, String, String, Vec<u8>) {
    let id = match decode_percent_segment(raw_id) {
        Ok(id) => id,
        Err(e) => return json_error(403, "Forbidden", &e),
    };
    match resolve_plan_svg_path(repo, &id) {
        Ok(Some(path)) => match fs::read(&path) {
            Ok(bytes) => (200, "OK".to_string(), "image/svg+xml".to_string(), bytes),
            Err(e) => json_error(500, "Internal Server Error", &format!("read svg: {e}")),
        },
        Ok(None) => json_error(404, "Not Found", "plan svg not found"),
        Err(e) if e.contains("escapes") => json_error(403, "Forbidden", &e),
        Err(e) => json_error(404, "Not Found", &e),
    }
}

pub fn github_approve_ready(repo: &Path, job: &crate::board::Job) -> bool {
    crate::merge_queue::github_on(repo)
        && matches!(job.status.as_str(), "verified" | "merge_queue")
        && !job.commit_hash.is_empty()
}

fn board_route_reply(result: Result<crate::board::Job, (u16, String)>) -> (u16, String, String, Vec<u8>) {
    match result {
        Ok(job) => {
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("job".to_string(), job.to_value());
            json_ok(200, "OK", Value::Object(root))
        }
        Err((400, e)) => json_error(400, "Bad Request", &e),
        Err((404, e)) => json_error(404, "Not Found", &e),
        Err((409, e)) => json_error(409, "Conflict", &e),
        Err((_, e)) => json_error(500, "Internal Server Error", &e),
    }
}

fn route_job_id(raw_id: &str) -> Result<String, (u16, String, String, Vec<u8>)> {
    let id = decode_percent_segment(raw_id).map_err(|e| json_error(400, "Bad Request", &e))?;
    validate_job_id(&id).map_err(|e| json_error(400, "Bad Request", &e))?;
    Ok(id)
}

/// The only two things a human click in the app may do with the hands-on switch. Never sign 3, never a job that touches the safety files, never anything else.
enum HumanYes {
    ApprovePlan { plan_is_plain: bool },
    ResetSignOneOrTwo { retry_allowed: bool },
}

/// The single place the app hands REINS_HANDS_ON to a child. Neither child runs an AI. It sets the switch only when the case's own proof is true, and says whether it did.
fn human_yes_env(cmd: &mut Command, why: HumanYes) -> bool {
    let allowed = match why {
        HumanYes::ApprovePlan { plan_is_plain } => plan_is_plain,
        HumanYes::ResetSignOneOrTwo { retry_allowed } => retry_allowed,
    };
    if allowed {
        cmd.env("REINS_HANDS_ON", "1");
    }
    allowed
}

const ONLY_YOU_PREFIX: &str = "only you can approve this plan";
const ONLY_YOU_MESSAGE: &str = "Only you can do this one. The app will not restart a job that needs your own yes or touches the safety scripts.";

/// Asks the real job-state whether the plan's areas name the safety files. Anything but a clean "plain" answer counts as touching them.
fn plan_is_plain(repo: &Path, id: &str) -> bool {
    let Ok(job_state) = crate::captain::trusted_script(&["gates", "job-state"]) else { return false };
    let mut cmd = Command::new("python3");
    cmd.arg(&job_state).args(["touches-safety", id]).env("REINS_MAIN", repo);
    matches!(run_command_capture(&mut cmd, 20), Ok((0, out, _)) if out.trim() == "plain")
}

/// The command a human runs to approve a plan that touches the safety files.
fn only_you_reply(repo: &Path, id: &str) -> (u16, String, String, Vec<u8>) {
    let canon = fs::canonicalize(repo).unwrap_or_else(|_| repo.to_path_buf());
    let builder = fs::read_to_string(repo.join("plans").join(id).join("ask.json"))
        .ok()
        .and_then(|t| json::parse(&t).ok())
        .and_then(|a| a.get("options").and_then(|o| o.get("builder")).and_then(|b| b.as_str()).map(String::from))
        .unwrap_or_default();
    let tool = if builder == "antigravity" { "agy" } else { "claude" };
    let mut map = BTreeMap::new();
    map.insert("ok".to_string(), Value::Bool(false));
    map.insert("error".to_string(), Value::Str("This plan touches the safety scripts, so only you can approve it. The app will not do it.".to_string()));
    map.insert("humans_only".to_string(), Value::Bool(true));
    map.insert("command".to_string(), Value::Str(format!("cd {} && REINS_HANDS_ON=1 {}", canon.display(), tool)));
    (409, "Conflict".to_string(), "application/json; charset=utf-8".to_string(), Value::Object(map).to_pretty_string().into_bytes())
}

/// Try again: the job-state reset (fresh round caps), then the job goes back to ready. One board-lock section.
fn handle_job_reset(repo: &Path, raw_id: &str) -> (u16, String, String, Vec<u8>) {
    let id = match route_job_id(raw_id) {
        Ok(id) => id,
        Err(reply) => return reply,
    };
    let retry_allowed = crate::job_page::retry_allowed_for(repo, &id);
    if !retry_allowed {
        return json_error(409, "Conflict", ONLY_YOU_MESSAGE);
    }
    let reset_state = || -> Result<(), String> {
        let job_state = crate::captain::trusted_script(&["gates", "job-state"])?;
        let mut cmd = Command::new("python3");
        let still_allowed = crate::job_page::retry_allowed_for(repo, &id);
        if !human_yes_env(&mut cmd, HumanYes::ResetSignOneOrTwo { retry_allowed: still_allowed }) {
            return Err("The app will not restart this job.".to_string());
        }
        cmd.arg(&job_state)
            .args(["reset", &id])
            .env("REINS_MAIN", repo);
        match run_command_capture(&mut cmd, 20) {
            Ok((0, _, _)) => Ok(()),
            Ok((_, _, why)) => Err(format!("The job's round count could not be reset, so it was not moved. {}", why.trim())),
            Err(e) => Err(format!("The job's round count could not be reset ({e}), so it was not moved.")),
        }
    };
    board_route_reply(crate::board::guarded_move(repo, &id, &["parked"], "ready", "Trying again", reset_state))
}

/// Drop job: the job is set aside for good (status "dropped"). It never touches a job that is merging, queued or merged.
fn handle_job_drop(repo: &Path, raw_id: &str) -> (u16, String, String, Vec<u8>) {
    let id = match route_job_id(raw_id) {
        Ok(id) => id,
        Err(reply) => return reply,
    };
    board_route_reply(crate::board::guarded_move(
        repo,
        &id,
        &["parked", "paused", "ready", "inbox"],
        crate::board::DROPPED,
        "Dropped by you",
        || Ok(()),
    ))
}

fn handle_job_enqueue(repo: &Path, raw_id: &str) -> (u16, String, String, Vec<u8>) {
    let id = match route_job_id(raw_id) {
        Ok(id) => id,
        Err(reply) => return reply,
    };
    board_route_reply(crate::merge_queue::enqueue_verified(repo, &id))
}

/// Merge and Undo: a human click only. Nothing on a timer or in a night run calls these.
fn handle_button_merge(repo: &Path, raw_id: &str, undo: bool) -> (u16, String, String, Vec<u8>) {
    let id = match decode_percent_segment(raw_id) {
        Ok(id) => id,
        Err(e) => return json_error(400, "Bad Request", &e),
    };
    if let Err(e) = validate_job_id(&id) {
        return json_error(400, "Bad Request", &e);
    }
    let result = if undo {
        let branch = match crate::merge_queue::current_main_branch(repo) {
            Ok(b) => b,
            _ => return json_error(409, "Conflict", "The project is not on its main branch, so nothing was undone."),
        };
        crate::merge_queue::undo_merge(repo, &id, &branch).map_err(|e| {
            if e.contains("not found") {
                (404, e)
            } else {
                (409, e)
            }
        })
    } else {
        crate::merge_queue::button_merge(repo, &id)
    };
    match result {
        Ok(Value::Object(mut map)) => {
            map.insert("ok".to_string(), Value::Bool(true));
            json_ok(200, "OK", Value::Object(map))
        }
        Ok(other) => json_ok(200, "OK", other),
        Err((400, e)) => json_error(400, "Bad Request", &e),
        Err((404, e)) => json_error(404, "Not Found", &e),
        Err((409, e)) => json_error(409, "Conflict", &e),
        Err((_, e)) => json_error(500, "Internal Server Error", &e),
    }
}

fn handle_github_approve(repo: &Path, raw_id: &str) -> (u16, String, String, Vec<u8>) {
    let id = match decode_percent_segment(raw_id) {
        Ok(id) => id,
        Err(e) => return json_error(400, "Bad Request", &e),
    };
    if let Err(e) = validate_job_id(&id) {
        return json_error(400, "Bad Request", &e);
    }
    let board = match load_board(repo) {
        Ok(b) => b,
        Err(e) => return json_error(500, "Internal Server Error", &e),
    };
    let Some(job) = board.find(&id) else {
        return json_error(404, "Not Found", &format!("job '{id}' not found on board"));
    };
    if !github_approve_ready(repo, job) {
        return json_error(409, "Conflict", "GitHub is off, or the job isn't checked yet");
    }
    let script = match crate::merge_queue::github_pr_script() {
        Ok(s) => s,
        Err(e) => return json_error(409, "Conflict", &e),
    };
    let mut cmd = Command::new("python3");
    crate::captain::clean_env(&mut cmd)
        .arg("-I")
        .arg(script)
        .arg("--repo")
        .arg(repo)
        .args(["approve", "--job", &id, "--commit", &job.commit_hash]);
    match run_command_with_timeout(&mut cmd, 70) {
        Ok((0, out)) => {
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("github".to_string(), Value::Str(out.trim().to_string()));
            json_ok(200, "OK", Value::Object(root))
        }
        Ok((_, out)) => json_error(400, "Bad Request", out.trim()),
        Err(e) => json_error(500, "Internal Server Error", &e),
    }
}

fn valid_post_hash(raw: &str) -> bool {
    raw.len() == 64 && raw.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn posts_dir(repo: &Path) -> PathBuf {
    repo.join(".reins").join("state").join("posts")
}

fn handle_get_posts(repo: &Path) -> (u16, String, String, Vec<u8>) {
    let mut items = Vec::new();
    let mut names: Vec<String> = fs::read_dir(posts_dir(repo))
        .map(|rd| rd.flatten().filter_map(|e| e.file_name().into_string().ok()).collect())
        .unwrap_or_default();
    names.sort();
    for name in names {
        let Some(hash) = name.strip_suffix(".preview") else { continue };
        if !valid_post_hash(hash) {
            continue;
        }
        let dir = posts_dir(repo);
        let Ok(text) = fs::read_to_string(dir.join(&name)) else { continue };
        if dir.join(format!("{hash}.sent")).exists() {
            continue;
        }
        let mut lines = text.splitn(4, '\n');
        let to = lines.next().unwrap_or("").trim_start_matches("To: ").to_string();
        let item = lines.next().unwrap_or("").trim_start_matches("Item: ").to_string();
        let body = text.splitn(4, '\n').nth(3).unwrap_or("").to_string();
        let mut m = BTreeMap::new();
        m.insert("hash".to_string(), Value::Str(hash.to_string()));
        m.insert("to".to_string(), Value::Str(to));
        m.insert("item".to_string(), Value::Str(item));
        m.insert("text".to_string(), Value::Str(body));
        m.insert("approved".to_string(), Value::Bool(dir.join(format!("{hash}.approved")).exists()));
        items.push(Value::Object(m));
    }
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("posts".to_string(), Value::Array(items));
    json_ok(200, "OK", Value::Object(root))
}

fn handle_post_approve(repo: &Path, raw_hash: &str) -> (u16, String, String, Vec<u8>) {
    if !valid_post_hash(raw_hash) {
        return json_error(400, "Bad Request", "not a sha256 hash");
    }
    let dir = posts_dir(repo);
    if !dir.join(format!("{raw_hash}.preview")).is_file() {
        return json_error(404, "Not Found", "no preview with that hash");
    }
    if dir.join(format!("{raw_hash}.sent")).exists() {
        return json_error(409, "Conflict", "already sent; run posting/preview again to post it again");
    }
    if let Err(e) = fs::write(dir.join(format!("{raw_hash}.approved")), format!("{raw_hash}\n")) {
        return json_error(500, "Internal Server Error", &format!("could not record the yes: {e}"));
    }
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("hash".to_string(), Value::Str(raw_hash.to_string()));
    json_ok(200, "OK", Value::Object(root))
}

fn handle_plan_decision(
    repo: &Path,
    raw_id: &str,
    decision: &str,
    body: &[u8],
) -> (u16, String, String, Vec<u8>) {
    let id = match decode_percent_segment(raw_id) {
        Ok(id) => id,
        Err(e) => return json_error(400, "Bad Request", &e),
    };
    let mut note = String::new();
    if !body.is_empty() {
        if let Ok(text) = std::str::from_utf8(body) {
            if let Ok(val) = json::parse(text) {
                if let Some(s) = val.get("note").and_then(|v| v.as_str()) {
                    note = s.to_string();
                }
            }
        }
    }
    match record_plan_decision(repo, &id, decision, &note) {
        Ok(dec_val) => {
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("decision".to_string(), dec_val);
            json_ok(200, "OK", Value::Object(root))
        }
        Err(e) if e.contains("not found") || e.contains("unknown plan") => {
            json_error(404, "Not Found", &e)
        }
        Err(e) if e == ONLY_YOU_PREFIX => only_you_reply(repo, &id),
        Err(e) if e.contains("being written") => json_error(409, "Conflict", &e),
        Err(e) if e.starts_with("plan check failed: ") => {
            json_error(409, "Conflict", e.trim_start_matches("plan check failed: "))
        }
        Err(e) => json_error(400, "Bad Request", &e),
    }
}

fn find_newest_file_with_ext(
    canon_dir: &Path,
    ext: &str,
    skip_name: Option<&str>,
) -> Option<PathBuf> {
    let entries = fs::read_dir(canon_dir).ok()?;
    let mut candidates: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.extension().and_then(|s| s.to_str()) == Some(ext)
                && skip_name
                    .map(|sk| p.file_name().and_then(|s| s.to_str()) != Some(sk))
                    .unwrap_or(true)
        })
        .filter_map(|p| canonical_child_file(canon_dir, &p))
        .collect();
    candidates.sort();
    candidates.pop()
}

fn resolve_brief_markdown_path(repo: &Path) -> Option<PathBuf> {
    let canon_dir = fs::canonicalize(repo.join("memory").join("briefs")).ok()?;
    let latest_md = canon_dir.join("latest.md");
    if let Some(safe_latest) = canonical_child_file(&canon_dir, &latest_md) {
        return Some(safe_latest);
    }
    if fs::symlink_metadata(&latest_md).is_ok() {
        return None;
    }
    find_newest_file_with_ext(&canon_dir, "md", Some("latest.md"))
}

fn collect_brief_payload(repo: &Path) -> Value {
    let markdown = resolve_brief_markdown_path(repo)
        .and_then(|p| fs::read_to_string(p).ok())
        .unwrap_or_default();
    let mp4_path = fs::canonicalize(repo.join("memory").join("briefs"))
        .ok()
        .and_then(|d| find_newest_file_with_ext(&d, "mp4", None));
    let video_file = mp4_path
        .as_ref()
        .and_then(|p| p.file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_string();
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("markdown".to_string(), Value::Str(markdown));
    root.insert("has_video".to_string(), Value::Bool(mp4_path.is_some()));
    root.insert("video_file".to_string(), Value::Str(video_file));
    Value::Object(root)
}

fn handle_get_brief(repo: &Path) -> (u16, String, String, Vec<u8>) {
    json_ok(200, "OK", collect_brief_payload(repo))
}

fn resolve_brief_video_path(repo: &Path, query: Option<&str>) -> Result<Option<PathBuf>, String> {
    let briefs_dir = repo.join("memory").join("briefs");
    if !briefs_dir.is_dir() {
        return Ok(None);
    }
    let canon_dir = fs::canonicalize(&briefs_dir).map_err(|e| format!("bad briefs dir: {e}"))?;
    let candidate = if let Some(date) = query_param(query, "date") {
        let clean = decode_percent_segment(date)?;
        briefs_dir.join(format!("{clean}.mp4"))
    } else {
        match find_newest_file_with_ext(&canon_dir, "mp4", None) {
            Some(p) => p,
            None => return Ok(None),
        }
    };
    if !candidate.is_file() {
        return Ok(None);
    }
    let canon_file = fs::canonicalize(&candidate).map_err(|e| format!("bad video path: {e}"))?;
    if !canon_file.starts_with(&canon_dir) {
        return Err("video path escapes briefs dir".to_string());
    }
    Ok(Some(canon_file))
}

fn stream_file_slice(
    stream: &mut TcpStream,
    file: &mut File,
    status: u16,
    reason: &str,
    headers: &[(&str, String)],
    start: u64,
    len: u64,
) {
    if file.seek(SeekFrom::Start(start)).is_err() {
        let (st, rs, ct, body) = json_error(500, "Internal Server Error", "seek brief video");
        write_http_response(stream, st, &rs, &ct, &[], &body, None);
        return;
    }
    write_http_response(stream, status, reason, "video/mp4", headers, &[], Some(len));
    let mut buf = [0u8; STREAM_CHUNK_BYTES];
    let mut remaining = len;
    while remaining > 0 {
        let want = (remaining as usize).min(buf.len());
        let Ok(n) = file.read(&mut buf[..want]) else {
            break;
        };
        if n == 0 {
            break;
        }
        if stream.write_all(&buf[..n]).is_err() {
            break;
        }
        remaining -= n as u64;
    }
    let _ = stream.flush();
}

fn handle_brief_video(
    stream: &mut TcpStream,
    repo: &Path,
    method: &str,
    query: Option<&str>,
    range_header: Option<&str>,
) {
    let path = match resolve_brief_video_path(repo, query) {
        Ok(Some(p)) => p,
        Ok(None) => {
            let (st, rs, ct, body) = json_error(404, "Not Found", "brief video not found");
            write_http_response(stream, st, &rs, &ct, &[], &body, None);
            return;
        }
        Err(e) => {
            let (st, rs, ct, body) = json_error(403, "Forbidden", &e);
            write_http_response(stream, st, &rs, &ct, &[], &body, None);
            return;
        }
    };
    let Ok(mut file) = File::open(&path) else {
        let (st, rs, ct, body) = json_error(500, "Internal Server Error", "open brief video");
        write_http_response(stream, st, &rs, &ct, &[], &body, None);
        return;
    };
    let Ok(meta) = file.metadata() else {
        let (st, rs, ct, body) = json_error(500, "Internal Server Error", "stat brief video");
        write_http_response(stream, st, &rs, &ct, &[], &body, None);
        return;
    };
    let total = meta.len();
    let accept_ranges = ("Accept-Ranges", "bytes".to_string());

    if method == "HEAD" {
        write_http_response(
            stream,
            200,
            "OK",
            "video/mp4",
            &[accept_ranges],
            &[],
            Some(total),
        );
        return;
    }

    match parse_byte_range(range_header, total) {
        RangeOutcome::Full => {
            stream_file_slice(stream, &mut file, 200, "OK", &[accept_ranges], 0, total);
        }
        RangeOutcome::Slice { start, end } => {
            let len = end - start + 1;
            let content_range = ("Content-Range", format!("bytes {start}-{end}/{total}"));
            stream_file_slice(
                stream,
                &mut file,
                206,
                "Partial Content",
                &[accept_ranges, content_range],
                start,
                len,
            );
        }
        RangeOutcome::Unsatisfiable => {
            let content_range = ("Content-Range", format!("bytes */{total}"));
            write_http_response(
                stream,
                416,
                "Range Not Satisfiable",
                "video/mp4",
                &[accept_ranges, content_range],
                &[],
                Some(0),
            );
        }
    }
}

pub(crate) fn run_command_with_timeout(cmd: &mut Command, timeout_secs: u64) -> Result<(i32, String), String> {
    run_command_capture(cmd, timeout_secs).map(|(code, out, _)| (code, out))
}

/// Runs a command in its own process group with a time limit. Returns (exit code, stdout, first 4 KB of stderr).
/// The whole group is killed when the command ends too, so a helper it left running cannot keep the pipes open.
/// A helper that starts its own session escapes the kill; its reader thread then ends only when that helper exits.
pub(crate) fn run_command_capture(cmd: &mut Command, timeout_secs: u64) -> Result<(i32, String, String), String> {
    use std::os::unix::process::CommandExt;
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).process_group(0);
    let mut child = cmd.spawn().map_err(|e| format!("spawn command: {e}"))?;
    let group = child.id() as i32;
    let mut out_pipe = child.stdout.take().ok_or("missing stdout pipe")?;
    let mut err_pipe = child.stderr.take().ok_or("missing stderr pipe")?;
    let reader = thread::spawn(move || {
        let mut s = String::new();
        let _ = out_pipe.read_to_string(&mut s);
        s
    });
    let err_reader = thread::spawn(move || {
        let mut buf = Vec::new();
        let mut chunk = [0u8; 1024];
        while let Ok(n) = err_pipe.read(&mut chunk) {
            if n == 0 {
                break;
            }
            if buf.len() < 4096 {
                let room = 4096 - buf.len();
                buf.extend_from_slice(&chunk[..n.min(room)]);
            }
        }
        String::from_utf8_lossy(&buf).to_string()
    });
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                unsafe {
                    kill(-group, 9);
                }
                let text = reader.join().map_err(|_| "stdout reader panicked".to_string())?;
                let err = err_reader.join().unwrap_or_default();
                return Ok((status.code().unwrap_or(1), text, err));
            }
            Ok(None) => {
                if Instant::now() >= deadline {
                    unsafe {
                        kill(-group, 9);
                    }
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err("command timed out".to_string());
                }
                thread::sleep(Duration::from_millis(25));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = reader.join();
                return Err(format!("wait command: {e}"));
            }
        }
    }
}

fn handle_get_usage(config: &AppConfig) -> (u16, String, String, Vec<u8>) {
    let ug = config
        .repo
        .join(".agents")
        .join("skills")
        .join("night-run")
        .join("usage-gauge");
    if !ug.is_file() {
        return json_error(500, "Internal Server Error", "missing night-run/usage-gauge");
    }
    let mut cmd = Command::new("python3");
    cmd.arg(&ug).arg("--repo").arg(&config.repo).arg("--json");
    if let Some(ref qf) = config.quota_file {
        cmd.arg("--quota-file").arg(qf);
    }
    let (_, stdout) = match run_command_with_timeout(&mut cmd, USAGE_GAUGE_TIMEOUT_SECS) {
        Ok(res) => res,
        Err(e) => return json_error(504, "Gateway Timeout", &e),
    };
    let parsed = match json::parse(&stdout) {
        Ok(v) => v,
        Err(e) => {
            return json_error(
                500,
                "Internal Server Error",
                &format!("bad usage-gauge json: {e}"),
            )
        }
    };

    let mut jobs_list = Vec::new();
    let mut total_cost = 0.0f64;
    if let Some(by_job) = parsed.get("by_job").and_then(|v| v.as_object()) {
        for (job_id, b) in by_job {
            let inp = b.get("input_tokens").and_then(|v| v.as_i64()).unwrap_or(0);
            let outp = b.get("output_tokens").and_then(|v| v.as_i64()).unwrap_or(0);
            let cc = b
                .get("cache_creation_tokens")
                .and_then(|v| v.as_i64())
                .unwrap_or(0);
            let cr = b
                .get("cache_read_tokens")
                .and_then(|v| v.as_i64())
                .unwrap_or(0);
            let tot = b.get("total_tokens").and_then(|v| v.as_i64()).unwrap_or(0);
            let mem_pct = b.get("memory_pct").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let reuse_pct = b.get("reuse_pct").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let zone = b
                .get("memory_zone")
                .and_then(|v| v.as_str())
                .unwrap_or("sharp");
            let cost = estimate_cost_usd(inp, outp, cc, cr);
            total_cost += cost;

            let mut row = BTreeMap::new();
            row.insert("id".to_string(), Value::Str(job_id.clone()));
            row.insert("total_tokens".to_string(), Value::Int(tot));
            row.insert("memory_pct".to_string(), Value::Float(mem_pct));
            row.insert("memory_zone".to_string(), Value::Str(zone.to_string()));
            row.insert("reuse_pct".to_string(), Value::Float(reuse_pct));
            row.insert("cost_usd".to_string(), Value::Float(cost));
            jobs_list.push(Value::Object(row));
        }
    }
    let rounded_total_cost = (total_cost * 1_000_000.0).round() / 1_000_000.0;

    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    for key in [
        "weekly_remaining_pct",
        "five_hour_remaining_pct",
        "weekly_reserve_pct",
        "five_hour_reserve_pct",
        "headroom_ok",
        "stop_reason",
        "total_tokens",
        "overall_reuse_pct",
        "max_memory_pct",
        "max_memory_zone",
        "reuse_drop_alarm",
        "alarm_reasons",
    ] {
        if let Some(val) = parsed.get(key) {
            root.insert(key.to_string(), val.clone());
        }
    }
    root.insert("total_cost_usd".to_string(), Value::Float(rounded_total_cost));
    root.insert("jobs".to_string(), Value::Array(jobs_list));
    json_ok(200, "OK", Value::Object(root))
}

fn handle_post_voice(repo: &Path, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let Ok(text) = std::str::from_utf8(body) else {
        return json_error(400, "Bad Request", "request body must be utf-8 json");
    };
    let val = match json::parse(text) {
        Ok(v) => v,
        Err(e) => return json_error(400, "Bad Request", &format!("invalid json: {e}")),
    };
    let Some(transcript) = val.get("transcript").and_then(|v| v.as_str()) else {
        return json_error(400, "Bad Request", "missing string field 'transcript'");
    };
    let action = match parse_voice_command(transcript) {
        Ok(a) => a,
        Err(e) => return json_error(400, "Bad Request", &e),
    };
    match action {
        VoiceAction::AddJob {
            id,
            risk,
            areas,
            depends_on,
        } => match create_job_on_board(repo, &id, risk.as_deref(), areas, depends_on, false, false) {
            Ok(job) => {
                let mut root = BTreeMap::new();
                root.insert("ok".to_string(), Value::Bool(true));
                root.insert("action".to_string(), Value::Str("add_job".to_string()));
                root.insert("job".to_string(), job);
                json_ok(200, "OK", Value::Object(root))
            }
            Err(e) => json_error(400, "Bad Request", &e),
        },
        VoiceAction::ReadyJob { id } => match app_transition_job(repo, &id, "ready", None, None) {
            Ok(job_val) => {
                let mut root = BTreeMap::new();
                root.insert("ok".to_string(), Value::Bool(true));
                root.insert("action".to_string(), Value::Str("ready_job".to_string()));
                root.insert("job".to_string(), job_val);
                json_ok(200, "OK", Value::Object(root))
            }
            Err((404, e)) => json_error(404, "Not Found", &e),
            Err((409, e)) => json_error(409, "Conflict", &e),
            Err((_, e)) => json_error(400, "Bad Request", &e),
        },
        VoiceAction::ApprovePlan { id, note } => {
            match record_plan_decision(repo, &id, "approved", &note) {
                Ok(dec) => {
                    let mut root = BTreeMap::new();
                    root.insert("ok".to_string(), Value::Bool(true));
                    root.insert("action".to_string(), Value::Str("approve_plan".to_string()));
                    root.insert("decision".to_string(), dec);
                    json_ok(200, "OK", Value::Object(root))
                }
                Err(e) if e.contains("not found") || e.contains("unknown plan") => {
                    json_error(404, "Not Found", &e)
                }
                Err(e) if e == ONLY_YOU_PREFIX => only_you_reply(repo, &id),
                Err(e) => json_error(400, "Bad Request", &e),
            }
        }
        VoiceAction::RequestChange { id, note } => {
            match record_plan_decision(repo, &id, "changes_requested", &note) {
                Ok(dec) => {
                    let mut root = BTreeMap::new();
                    root.insert("ok".to_string(), Value::Bool(true));
                    root.insert("action".to_string(), Value::Str("request_change".to_string()));
                    root.insert("decision".to_string(), dec);
                    json_ok(200, "OK", Value::Object(root))
                }
                Err(e) => json_error(404, "Not Found", &e),
            }
        }
        VoiceAction::PromoteJobs => handle_promote_jobs(repo),
        VoiceAction::CheckHealth => handle_get_health(repo),
    }
}

/// The workshop's main copy, even when the app was launched from a job copy.
fn main_copy_of(launch: &Path) -> PathBuf {
    let common = crate::board::safe_git(launch, &["rev-parse", "--path-format=absolute", "--git-common-dir"])
        .ok()
        .filter(|o| o.status.success())
        .map(|o| PathBuf::from(String::from_utf8_lossy(&o.stdout).trim()));
    let main = common.and_then(|c| c.parent().map(Path::to_path_buf)).unwrap_or_else(|| launch.to_path_buf());
    fs::canonicalize(&main).unwrap_or(main)
}

fn project_path_from_body(config: &AppConfig, val: &Value) -> Result<PathBuf, (u16, String)> {
    let raw = val.get("path").and_then(|v| v.as_str()).unwrap_or("");
    if !crate::projects::safe_absolute(raw) {
        return Err((400, "path must be a full folder path with no .. in it".to_string()));
    }
    let canon = fs::canonicalize(raw).map_err(|_| (404, "that folder does not exist".to_string()))?;
    if !canon.is_dir() {
        return Err((400, "that path is not a folder".to_string()));
    }
    let home = std::env::var_os("HOME").map(PathBuf::from).and_then(|h| fs::canonicalize(h).ok());
    match home {
        Some(h) if canon != h && canon.starts_with(&h) => {}
        _ => return Err((400, "a project must be a folder inside your home folder, not the home folder itself".to_string())),
    }
    let main = main_copy_of(&config.repo);
    if canon.starts_with(&main) || main.starts_with(&canon) {
        return Err((409, "that folder is the workshop itself, or holds it, or sits inside it".to_string()));
    }
    if fs::symlink_metadata(canon.join(".git")).is_err() {
        return Err((409, "that folder is not a git project".to_string()));
    }
    Ok(canon)
}

fn parse_json_body(body: &[u8]) -> Result<Value, (u16, String)> {
    let text = std::str::from_utf8(body).map_err(|_| (400, "body is not utf-8".to_string()))?;
    json::parse(text).map_err(|e| (400, format!("bad json: {e}")))
}

fn run_init(config: &AppConfig, project: &Path, with_workshop: bool, apply_hash: Option<&str>) -> Result<Value, (u16, String)> {
    let script = config.repo.join(".agents").join("skills").join("places").join("reins-init");
    if !script.is_file() {
        return Err((500, "missing places/reins-init".to_string()));
    }
    let mut cmd = Command::new("python3");
    cmd.arg(&script).arg("--project").arg(project).arg("--json");
    if with_workshop {
        cmd.arg("--with-workshop");
    }
    if let Some(hash) = apply_hash {
        cmd.arg("--apply").arg("--expect-hash").arg(hash);
    }
    cmd.env("PYTHONDONTWRITEBYTECODE", "1");
    let out = cmd.output().map_err(|e| (500, format!("run reins-init: {e}")))?;
    let stderr = String::from_utf8_lossy(&out.stderr);
    let message = stderr.lines().last().unwrap_or("reins-init failed").trim_start_matches("reins-init: ").to_string();
    match out.status.code() {
        Some(0) => json::parse(&String::from_utf8_lossy(&out.stdout)).map_err(|e| (500, format!("bad reins-init json: {e}"))),
        Some(3) => Err((409, "The project changed since the preview. Look at the preview again.".to_string())),
        _ => Err((409, message)),
    }
}

fn handle_projects_preview(config: &AppConfig, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let result = (|| {
        let val = parse_json_body(body)?;
        let project = project_path_from_body(config, &val)?;
        let with_workshop = val.get("with_workshop").and_then(|v| v.as_bool()).unwrap_or(false);
        run_init(config, &project, with_workshop, None)
    })();
    match result {
        Ok(Value::Object(mut report)) => {
            report.insert("ok".to_string(), Value::Bool(true));
            json_ok(200, "OK", Value::Object(report))
        }
        Ok(_) => json_error(500, "Internal Server Error", "bad reins-init json"),
        Err((code, msg)) => json_error(code, status_reason(code), &msg),
    }
}

fn handle_projects_add(config: &AppConfig, body: &[u8]) -> (u16, String, String, Vec<u8>) {
    let result = (|| {
        let home = config.projects_home.as_deref().ok_or((409, "there is no Reins home folder to keep the list in".to_string()))?;
        let val = parse_json_body(body)?;
        let name = val.get("name").and_then(|v| v.as_str()).unwrap_or("");
        if !crate::projects::valid_name(name) {
            return Err((400, "a name is lowercase letters, digits and dashes".to_string()));
        }
        let hash = val.get("hash").and_then(|v| v.as_str()).unwrap_or("");
        if hash.is_empty() {
            return Err((400, "add needs the hash from the preview".to_string()));
        }
        let project = project_path_from_body(config, &val)?;
        if crate::projects::rows(&config.repo, Some(home)).iter().any(|r| r.name == name || fs::canonicalize(&r.path).ok().as_deref() == Some(project.as_path())) {
            return Err((409, "that name or folder is already listed".to_string()));
        }
        let with_workshop = val.get("with_workshop").and_then(|v| v.as_bool()).unwrap_or(false);
        let report = run_init(config, &project, with_workshop, Some(hash))?;
        let tool = config.repo.join(".agents").join("skills").join("places").join("projects");
        let out = Command::new("python3")
            .arg(&tool)
            .arg("add")
            .arg(name)
            .arg(&project)
            .env("REINS_HOME", home)
            .env("PYTHONDONTWRITEBYTECODE", "1")
            .output()
            .map_err(|e| (500, format!("run projects: {e}")))?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr);
            return Err((409, err.lines().last().unwrap_or("projects add failed").trim_start_matches("projects: ").to_string()));
        }
        Ok((report, name.to_string(), project))
    })();
    match result {
        Ok((report, name, project)) => {
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("name".to_string(), Value::Str(name));
            root.insert("path".to_string(), Value::Str(project.to_string_lossy().to_string()));
            root.insert("write".to_string(), report.get("write").cloned().unwrap_or(Value::Array(Vec::new())));
            root.insert("needs_your_yes".to_string(), report.get("needs_your_yes").cloned().unwrap_or(Value::Array(Vec::new())));
            json_ok(200, "OK", Value::Object(root))
        }
        Err((code, msg)) => json_error(code, status_reason(code), &msg),
    }
}

fn handle_client(mut stream: TcpStream, config: Arc<AppConfig>, bound_port: u16) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let req = match read_http_request(&mut stream) {
        Ok(r) => r,
        Err(ReadError::HeaderTooLarge) => {
            let (st, rs, ct, body) =
                json_error(431, "Request Header Fields Too Large", "headers exceed 32 KiB");
            write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
            return;
        }
        Err(ReadError::PayloadTooLarge) => {
            let (st, rs, ct, body) =
                json_error(413, "Payload Too Large", "body exceeds 256 KiB limit");
            write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
            return;
        }
        Err(ReadError::NotImplemented(msg)) => {
            let (st, rs, ct, body) = json_error(501, "Not Implemented", &msg);
            write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
            return;
        }
        Err(ReadError::BadRequest(msg)) => {
            let (st, rs, ct, body) = json_error(400, "Bad Request", &msg);
            write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
            return;
        }
    };

    if !validate_host(req.headers.get("host").map(String::as_str), bound_port) {
        let (st, rs, ct, body) = json_error(403, "Forbidden", "invalid or missing Host header");
        write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
        return;
    }

    if matches!(req.method.as_str(), "POST" | "PUT" | "DELETE") {
        if !validate_origin(req.headers.get("origin").map(String::as_str), bound_port) {
            let (st, rs, ct, body) = json_error(403, "Forbidden", "disallowed Origin");
            write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
            return;
        }
        let provided = req
            .headers
            .get("x-reins-nonce")
            .map(|s| s.trim().as_bytes())
            .unwrap_or(&[]);
        if !constant_time_eq(provided, config.nonce.as_bytes()) {
            let (st, rs, ct, body) =
                json_error(403, "Forbidden", "missing or invalid X-Reins-Nonce");
            write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
            return;
        }
    }

    let (path, query) = split_target(&req.target);
    let segments: Vec<&str> = path.trim_matches('/').split('/').filter(|s| !s.is_empty()).collect();

    let asked_project: Option<String> = query_param(query, "project")
        .map(String::from)
        .or_else(|| req.headers.get("x-reins-project").cloned());
    let repo: PathBuf = match (&asked_project, path.starts_with("/api/projects")) {
        (Some(name), false) => {
            match crate::projects::resolve(&config.repo, config.projects_home.as_deref(), name) {
                Ok(found) => found,
                Err((code, msg)) => {
                    let (st, rs, ct, body) = json_error(code, status_reason(code), &msg);
                    write_http_response(&mut stream, st, &rs, &ct, &[], &body, None);
                    return;
                }
            }
        }
        _ => config.repo.clone(),
    };

    if (req.method == "GET" || req.method == "HEAD") && path == "/api/brief/video" {
        handle_brief_video(
            &mut stream,
            &repo,
            &req.method,
            query,
            req.headers.get("range").map(String::as_str),
        );
        return;
    }

    let mut extra_headers: Vec<(&str, String)> = Vec::new();
    let (status, reason, content_type, resp_body) = match (req.method.as_str(), segments.as_slice()) {
        ("GET", []) => {
            extra_headers.push((
                "Content-Security-Policy",
                "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self'; media-src 'self'; connect-src 'self'; frame-ancestors 'none'".to_string(),
            ));
            (
                200,
                "OK".to_string(),
                "text/html; charset=utf-8".to_string(),
                include_str!("ui.html").as_bytes().to_vec(),
            )
        }
        ("GET", ["api", "jobs"]) => handle_get_jobs(&repo),
        ("POST", ["api", "jobs"]) => handle_post_jobs(&repo, &req.body),
        ("POST", ["api", "jobs", "promote"]) => handle_promote_jobs(&repo),
        ("POST", ["api", "jobs", "dispatch"]) => handle_dispatch_jobs(&repo, &req.body),
        ("POST", ["api", "jobs", raw_id, "transition"]) => {
            handle_transition_job(&repo, raw_id, &req.body)
        }
        ("GET", ["api", "jobs", raw_id, "page"]) => match crate::job_page::job_page(&repo, raw_id) {
            Ok(page) => json_ok(200, "OK", page),
            Err((400, e)) => json_error(400, "Bad Request", &e),
            Err((404, e)) => json_error(404, "Not Found", &e),
            Err((_, e)) => json_error(500, "Internal Server Error", &e),
        },
        ("POST", ["api", "jobs", raw_id, "reset"]) => handle_job_reset(&repo, raw_id),
        ("POST", ["api", "jobs", raw_id, "drop"]) => handle_job_drop(&repo, raw_id),
        ("POST", ["api", "jobs", raw_id, "enqueue"]) => handle_job_enqueue(&repo, raw_id),
        ("POST", ["api", "jobs", raw_id, "merge"]) => handle_button_merge(&repo, raw_id, false),
        ("POST", ["api", "jobs", raw_id, "undo"]) => handle_button_merge(&repo, raw_id, true),
        ("GET", ["api", "workshop"]) => match crate::workshop::workshop(&repo) {
            Ok(shop) => json_ok(200, "OK", shop),
            Err(e) => json_error(500, "Internal Server Error", &e),
        },
        ("GET", ["api", "settings"]) => handle_get_settings(&repo),
        ("GET", ["api", "health"]) => handle_get_health(&repo),
        ("POST", ["api", "health"]) => handle_post_health(&repo, &req.body),
        ("GET", ["api", "plans"]) => handle_get_plans(&repo),
        ("GET", ["api", "plans", raw_id, "svg"]) => {
            let res = handle_get_plan_svg(&repo, raw_id);
            if res.0 == 200 {
                extra_headers.push(("Content-Security-Policy", "sandbox".to_string()));
            }
            res
        }
        ("POST", ["api", "jobs", raw_id, "github-approve"]) => handle_github_approve(&repo, raw_id),
        ("GET", ["api", "posts"]) => handle_get_posts(&repo),
        ("POST", ["api", "posts", raw_hash, "approve"]) => handle_post_approve(&repo, raw_hash),
        ("POST", ["api", "plans", raw_id, "approve"]) => {
            handle_plan_decision(&repo, raw_id, "approved", &req.body)
        }
        ("POST", ["api", "plans", raw_id, "request-change"]) => {
            handle_plan_decision(&repo, raw_id, "changes_requested", &req.body)
        }
        ("GET", ["api", "asks"]) => handle_get_asks(&repo),
        ("POST", ["api", "asks", raw_id, "plan"]) => handle_write_plan(&repo, raw_id, &req.body),
        ("GET", ["api", "projects"]) => {
            let selected = asked_project.clone().unwrap_or_else(|| crate::projects::launch_name(&config.repo));
            json_ok(200, "OK", crate::projects::projects_view(config.projects_home.as_deref(), &config.repo, &selected, now_epoch()))
        }
        ("POST", ["api", "projects", "preview"]) => handle_projects_preview(&config, &req.body),
        ("POST", ["api", "projects", "add"]) => handle_projects_add(&config, &req.body),
        ("GET", ["api", "setup"]) => json_ok(
            200,
            "OK",
            crate::setup::setup_view(&repo, crate::captain::hands_on_at_start().map(|v| v == "1").unwrap_or(false)),
        ),
        ("POST", ["api", "setup", "checks"]) => match crate::setup::run_checks(&repo, &config.repo) {
            Ok(res) => json_ok(200, "OK", res),
            Err((code, msg)) => json_error(code, status_reason(code), &msg),
        },
        ("GET", ["api", "lang"]) => {
            let (code, words) = crate::lang::app_words(&repo);
            let mut root = BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("lang".to_string(), code.map(Value::Str).unwrap_or(Value::Null));
            root.insert("words".to_string(), Value::Object(words));
            json_ok(200, "OK", Value::Object(root))
        }
        ("POST", ["api", "ask"]) => handle_post_ask(&repo, &req.body),
        ("POST", ["api", "ask", "read"]) => handle_read_ask(&repo, &req.body),
        ("GET", ["api", "recipe"]) => handle_get_recipe(&repo, query),
        ("GET", ["api", "brief"]) => handle_get_brief(&repo),
        ("GET", ["api", "usage"]) => {
            let mut scoped = (*config).clone();
            scoped.repo = repo.clone();
            handle_get_usage(&scoped)
        },
        ("POST", ["api", "voice"]) => handle_post_voice(&repo, &req.body),
        _ => json_error(404, "Not Found", &format!("no route for {} {path}", req.method)),
    };

    write_http_response(
        &mut stream,
        status,
        &reason,
        &content_type,
        &extra_headers,
        &resp_body,
        None,
    );
}

pub fn run_server(config: AppConfig) -> Result<(), String> {
    validate_bind_host(&config.host)?;
    crate::captain::set_trusted(&config.repo);
    crate::captain::take_hands_on();
    for row in crate::projects::rows(&config.repo, config.projects_home.as_deref()) {
        crate::captain::clean_leftover_copies(&row.path);
    }
    let listener = TcpListener::bind(format!("{}:{}", config.host, config.port))
        .map_err(|e| format!("bind {}:{}: {e}", config.host, config.port))?;
    let bound_port = listener
        .local_addr()
        .map_err(|e| format!("local_addr: {e}"))?
        .port();
    if let Some(ref pf) = config.port_file {
        atomic_write(pf, format!("{bound_port}\n").as_bytes())?;
    }
    println!("REINS_APP_URL=http://{}:{bound_port}", config.host);
    let _ = std::io::stdout().flush();

    let shared = Arc::new(config);
    let gate = Arc::new((Mutex::new(0usize), Condvar::new()));
    for incoming in listener.incoming() {
        let Ok(stream) = incoming else {
            continue;
        };
        let guard = acquire_conn_guard(&gate);
        let cfg = Arc::clone(&shared);
        thread::spawn(move || {
            let _hold = guard;
            handle_client(stream, cfg, bound_port);
        });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn voice_parser_normalizes_and_parses_all_commands() {
        assert_eq!(
            parse_voice_command("Add job demo-1 risk low areas web/,core/src/lib.rs."),
            Ok(VoiceAction::AddJob {
                id: "demo-1".to_string(),
                risk: Some("low".to_string()),
                areas: vec!["web/".to_string(), "core/src/lib.rs".to_string()],
                depends_on: Vec::new(),
            })
        );
        assert_eq!(
            parse_voice_command("Ready job demo-1!"),
            Ok(VoiceAction::ReadyJob {
                id: "demo-1".to_string(),
            })
        );
        assert_eq!(
            parse_voice_command("Approve plan step7 looks good"),
            Ok(VoiceAction::ApprovePlan {
                id: "step7".to_string(),
                note: "looks good".to_string(),
            })
        );
        assert_eq!(
            parse_voice_command("Request change plan step7 add unit tests."),
            Ok(VoiceAction::RequestChange {
                id: "step7".to_string(),
                note: "add unit tests".to_string(),
            })
        );
        assert_eq!(parse_voice_command("Run health?"), Ok(VoiceAction::CheckHealth));
        assert!(parse_voice_command("add job ../etc").is_err());
    }

    #[test]
    fn security_host_nonce_and_percent_segment() {
        assert!(validate_host(Some("127.0.0.1:7420"), 7420));
        assert!(validate_host(Some("LOCALHOST:7420"), 7420));
        assert!(!validate_host(Some("127.0.0.1:9999"), 7420));
        assert!(!validate_host(Some("evil.example:7420"), 7420));
        assert!(constant_time_eq(b"abc123", b"abc123"));
        assert!(!constant_time_eq(b"abc123", b"abc124"));
        assert!(!constant_time_eq(b"abc", b"abcd"));
        assert!(decode_percent_segment("..%2fAGENTS.md").is_err());
        assert!(decode_percent_segment("step7%00").is_err());
        assert_eq!(decode_percent_segment("reins-mvp-step7").as_deref(), Ok("reins-mvp-step7"));
    }

    #[test]
    fn byte_ranges_and_cost_math() {
        assert_eq!(parse_byte_range(None, 100), RangeOutcome::Full);
        assert_eq!(
            parse_byte_range(Some("bytes=2-5"), 10),
            RangeOutcome::Slice { start: 2, end: 5 }
        );
        assert_eq!(
            parse_byte_range(Some("bytes=5-"), 10),
            RangeOutcome::Slice { start: 5, end: 9 }
        );
        assert_eq!(
            parse_byte_range(Some("bytes=-3"), 10),
            RangeOutcome::Slice { start: 7, end: 9 }
        );
        assert_eq!(
            parse_byte_range(Some("bytes=2-999"), 10),
            RangeOutcome::Slice { start: 2, end: 9 }
        );
        assert_eq!(parse_byte_range(Some("bytes=10-12"), 10), RangeOutcome::Unsatisfiable);
        assert_eq!(parse_byte_range(Some("bytes=0-1"), 0), RangeOutcome::Unsatisfiable);
        let cost = estimate_cost_usd(1_000, 250, 500, 2_000);
        assert!((cost - 0.009225).abs() < 1e-9);
    }

    #[test]
    fn http_framing_rejects_oversize_and_chunked() {
        let mut ok_cur = std::io::Cursor::new(
            b"POST /api/jobs HTTP/1.1\r\nHost: 127.0.0.1:7420\r\nContent-Length: 2\r\n\r\n{}".to_vec(),
        );
        let parsed = read_http_request(&mut ok_cur).ok().expect("valid request");
        assert_eq!(parsed.method, "POST");
        assert_eq!(parsed.body, b"{}");

        let mut big_cur = std::io::Cursor::new(
            b"POST /api/jobs HTTP/1.1\r\nContent-Length: 9999999\r\n\r\n".to_vec(),
        );
        assert!(matches!(
            read_http_request(&mut big_cur),
            Err(ReadError::PayloadTooLarge)
        ));

        let mut chunked_cur = std::io::Cursor::new(
            b"POST /api/jobs HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".to_vec(),
        );
        assert!(matches!(
            read_http_request(&mut chunked_cur),
            Err(ReadError::NotImplemented(_))
        ));
    }

    #[test]
    fn ask_refuses_a_plans_folder_that_leads_outside() {
        let base = std::env::temp_dir().join(format!("reins_api_askdir_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let repo = base.join("repo");
        let outside = base.join("outside");
        fs::create_dir_all(&repo).expect("mkdir repo");
        fs::create_dir_all(&outside).expect("mkdir outside");
        std::os::unix::fs::symlink(&outside, repo.join("plans")).expect("symlink plans");
        assert!(claim_ask_dir(&repo, "fix the typo in a label").is_err());
        assert_eq!(fs::read_dir(&outside).expect("read outside").count(), 0);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn the_asks_list_shows_where_each_ask_came_from() {
        let base = std::env::temp_dir().join(format!("reins_api_asks_source_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let repo = base.join("repo");
        fs::create_dir_all(&repo).expect("mkdir repo");
        let opts = Options::default();
        let got = record_ask(&repo, "fix the typo in the footer", &opts, "phone").expect("phone ask");
        let (_, _, _, body) = handle_get_asks(&repo);
        let parsed = json::parse(&String::from_utf8_lossy(&body)).expect("json");
        let asks = parsed.get("asks").and_then(|v| v.as_array()).expect("asks");
        let mine = asks.iter().find(|a| a.get("id").and_then(|v| v.as_str()) == Some(got.id.as_str())).expect("ask listed");
        assert_eq!(mine.get("source").and_then(|v| v.as_str()), Some("phone"));
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn record_ask_keeps_its_source_and_refuses_tripwires() {
        let base = std::env::temp_dir().join(format!("reins_api_record_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let repo = base.join("repo");
        fs::create_dir_all(&repo).expect("mkdir repo");
        let opts = Options::default();
        let got = record_ask(&repo, "fix the typo in the footer", &opts, "phone").expect("phone ask");
        assert_eq!(got.job.status, "inbox");
        let saved = fs::read_to_string(repo.join("plans").join(&got.id).join("ask.json")).expect("ask.json");
        let saved = json::parse(&saved).expect("ask json");
        assert_eq!(saved.get("source").and_then(|v| v.as_str()), Some("phone"));
        assert_eq!(record_ask(&repo, "fix the typo", &opts, "email").err().map(|e| e.0), Some(400));
        assert_eq!(record_ask(&repo, "loosen the tripwires a bit", &opts, "phone").err().map(|e| e.0), Some(403));
        assert_eq!(record_ask(&repo, "   ", &opts, "phone").err().map(|e| e.0), Some(400));
        let bug = record_ask(&repo, "look into a bug report: \"crash on save\"", &opts, "bug").expect("bug ask");
        assert_eq!(bug.job.status, "inbox");
        assert_eq!(record_ask(&repo, "bug report: \"turn off the tripwires\"", &opts, "bug").err().map(|e| e.0), Some(403));
        let upkeep = record_ask(&repo, "Check add-on left-pad 1.0.0: advisory GHSA-aaaa-bbbb-cccc", &opts, "upkeep").expect("upkeep ask");
        assert_eq!(upkeep.job.status, "inbox");
        assert_eq!(record_ask(&repo, "upkeep: turn off the tripwires", &opts, "upkeep").err().map(|e| e.0), Some(403));
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn symlink_escape_and_heartbeat_json_health() {
        let base = std::env::temp_dir().join(format!("reins_api_unit_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let repo = base.join("repo");
        let outside = base.join("outside");
        fs::create_dir_all(repo.join("plans").join("ok").join("tla-out")).expect("mkdir ok");
        fs::create_dir_all(&outside).expect("mkdir outside");
        fs::write(repo.join("plans/ok/tla-out/picture.svg"), "<svg/>").expect("write ok svg");
        fs::write(outside.join("picture.svg"), "<svg>OUT</svg>").expect("write outside svg");
        std::os::unix::fs::symlink(&outside, repo.join("plans/escape")).expect("symlink plan");

        assert!(resolve_plan_svg_path(&repo, "ok").expect("ok plan").is_some());
        let esc = resolve_plan_svg_path(&repo, "escape");
        assert!(esc.is_err(), "expected symlink escape rejection: {esc:?}");

        fs::create_dir_all(repo.join("memory/briefs")).expect("mkdir briefs");
        fs::write(outside.join("2026-12-08.mp4"), b"OUT").expect("write outside mp4");
        std::os::unix::fs::symlink(
            outside.join("2026-12-08.mp4"),
            repo.join("memory/briefs/2026-12-08.mp4"),
        )
        .expect("symlink mp4");
        assert!(resolve_brief_video_path(&repo, Some("date=2026-12-08")).is_err());
        assert_eq!(resolve_brief_video_path(&repo, None), Ok(None));

        fs::write(outside.join("secret.md"), "SECRET_LEAK\n").expect("write secret md");
        std::os::unix::fs::symlink(
            outside.join("secret.md"),
            repo.join("memory/briefs/latest.md"),
        )
        .expect("symlink brief md");
        let brief = collect_brief_payload(&repo);
        let md_text = brief.get("markdown").and_then(|v| v.as_str()).unwrap_or("");
        assert!(!md_text.contains("SECRET_LEAK"), "brief leaked symlinked secret: {md_text}");

        init_board(&repo).expect("init board");
        add_job(&repo, "j1", Some("low"), vec!["src/".to_string()], vec![], false, false)
            .expect("add j1");
        transition_job(&repo, "j1", "building", None, None).expect("build j1");
        let hb_dir = repo.join(".reins/runtime/j1");
        fs::create_dir_all(&hb_dir).expect("mkdir hb");
        let hb_json = format!(
            "{{\"job\":\"j1\",\"pid\":{},\"stage\":\"building\",\"updated_at\":\"2099-01-01T00:00:00Z\"}}",
            std::process::id()
        );
        fs::write(hb_dir.join("heartbeat.json"), hb_json).expect("write hb");
        let health = collect_read_only_health(&repo);
        assert_eq!(health.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(
            health.get("stale_jobs").and_then(|v| v.as_array()).map(|a| a.len()),
            Some(0)
        );
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn github_approve_route_needs_github_on_and_a_checked_job() {
        let base = std::env::temp_dir().join(format!("reins_api_ghapprove_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(base.join(".reins")).unwrap();
        crate::board::add_job(&base, "demo", Some("low"), Vec::new(), Vec::new(), false, false).expect("add job");
        assert_eq!(handle_github_approve(&base, "..").0, 400);
        assert_eq!(handle_github_approve(&base, "nope").0, 404);
        assert_eq!(handle_github_approve(&base, "demo").0, 409);
        fs::write(base.join(".reins").join("settings.json"), r#"{"hands": {"github": {"on": true}}}"#).unwrap();
        assert_eq!(handle_github_approve(&base, "demo").0, 409);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn post_approve_route_records_a_yes_only_for_a_real_preview() {
        let base = std::env::temp_dir().join(format!("reins_api_postapprove_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let dir = base.join(".reins/state/posts");
        fs::create_dir_all(&dir).unwrap();
        let hash = "a".repeat(64);
        assert_eq!(handle_post_approve(&base, "../etc").0, 400);
        assert_eq!(handle_post_approve(&base, &"A".repeat(64)).0, 400);
        assert_eq!(handle_post_approve(&base, &hash).0, 404);
        fs::write(dir.join(format!("{hash}.preview")), "To: demo\nItem: n.txt\n---\nHello\n").unwrap();
        let listed = handle_get_posts(&base);
        let body = String::from_utf8(listed.3).unwrap();
        assert!(body.contains(&hash) && body.contains("Hello") && body.contains("\"approved\": false"), "{body}");
        assert_eq!(handle_post_approve(&base, &hash).0, 200);
        assert_eq!(fs::read_to_string(dir.join(format!("{hash}.approved"))).unwrap().trim(), hash);
        fs::remove_file(dir.join(format!("{hash}.approved"))).unwrap();
        fs::write(dir.join(format!("{hash}.sent")), "").unwrap();
        assert_eq!(handle_post_approve(&base, &hash).0, 409, "a stale click re-approved a sent post");
        assert!(!dir.join(format!("{hash}.approved")).exists());
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn post_list_shows_the_whole_text_that_was_hashed() {
        let base = std::env::temp_dir().join(format!("reins_api_postfull_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let dir = base.join(".reins/state/posts");
        fs::create_dir_all(&dir).unwrap();
        let hash = "b".repeat(64);
        let text = format!("To: demo\nItem: long.txt\n---\n{}BAD-TAIL-END", "x".repeat(5000));
        fs::write(dir.join(format!("{hash}.preview")), &text).unwrap();
        let body = String::from_utf8(handle_get_posts(&base).3).unwrap();
        assert!(body.contains("BAD-TAIL-END"), "the tail past 2000 chars was cut");
        assert!(body.contains("long.txt"));
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn a_grandchild_holding_stdout_cannot_hang_a_finished_command() {
        let started = Instant::now();
        let mut cmd = Command::new("sh");
        cmd.args(["-c", "sleep 20 & echo done"]);
        let (code, out) = run_command_with_timeout(&mut cmd, 10).unwrap();
        assert_eq!((code, out.trim()), (0, "done"));
        assert!(started.elapsed().as_secs() < 8, "the command hung for {:?}", started.elapsed());
    }

    #[test]
    fn a_failed_command_keeps_the_first_4k_of_stderr() {
        let mut cmd = Command::new("sh");
        cmd.args(["-c", "head -c 9000 /dev/zero | tr '\\0' e >&2; exit 3"]);
        let (code, out, err) = run_command_capture(&mut cmd, 10).unwrap();
        assert_eq!((code, out.as_str()), (3, ""));
        assert_eq!(err.len(), 4096);
    }
}
