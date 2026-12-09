use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use crate::json::{self, Value};

const MAX_LIST_BYTES: u64 = 256 * 1024;
const MAX_LEDGER_BYTES: u64 = 32 * 1024 * 1024;
const MAX_PROJECTS: usize = 200;

pub fn default_home() -> Option<PathBuf> {
    if let Some(h) = std::env::var_os("REINS_HOME") {
        return Some(PathBuf::from(h));
    }
    std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".reins"))
}

pub fn week_start(now: u64) -> u64 {
    let days = now / 86_400;
    (days - (days + 3) % 7) * 86_400
}

fn read_capped(path: &Path, cap: u64) -> Option<String> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_file() || meta.len() > cap {
        return None;
    }
    fs::read_to_string(path).ok()
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 41
        && name.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        && !name.starts_with('-')
}

pub fn week_tokens(home: &Path, now: u64) -> BTreeMap<String, i64> {
    let mut totals = BTreeMap::new();
    let since = week_start(now) as f64;
    let Some(text) = read_capped(&home.join("ledger.jsonl"), MAX_LEDGER_BYTES) else {
        return totals;
    };
    for line in text.lines() {
        let Ok(rec) = json::parse(line) else { continue };
        let at = rec.get("at").and_then(|v| v.as_f64()).unwrap_or(-1.0);
        let tokens = rec.get("tokens").and_then(|v| v.as_i64()).unwrap_or(-1);
        let Some(project) = rec.get("project").and_then(|v| v.as_str()) else { continue };
        if at < since || at > now as f64 || tokens < 0 {
            continue;
        }
        *totals.entry(project.to_string()).or_insert(0) += tokens;
    }
    totals
}

fn job_counts(project: &Path) -> BTreeMap<String, Value> {
    let mut counts: BTreeMap<String, i64> = BTreeMap::new();
    let board = project.join(".reins").join("board").join("board.json");
    if let Some(val) = read_capped(&board, MAX_LEDGER_BYTES).and_then(|t| json::parse(&t).ok()) {
        for job in val.get("jobs").and_then(|j| j.as_array()).unwrap_or(&[]) {
            if let Some(status) = job.get("status").and_then(|s| s.as_str()) {
                *counts.entry(status.to_string()).or_insert(0) += 1;
            }
        }
    }
    counts.into_iter().map(|(k, v)| (k, Value::Int(v))).collect()
}

pub fn projects_view(home: &Path, now: u64) -> Value {
    let mut rows = Vec::new();
    let used = week_tokens(home, now);
    let list = read_capped(&home.join("projects.json"), MAX_LIST_BYTES).and_then(|t| json::parse(&t).ok());
    let entries = list.as_ref().and_then(|v| v.get("projects")).and_then(|p| p.as_array()).unwrap_or(&[]);
    for entry in entries.iter().take(MAX_PROJECTS) {
        let (Some(name), Some(path)) = (
            entry.get("name").and_then(|v| v.as_str()),
            entry.get("path").and_then(|v| v.as_str()),
        ) else {
            continue;
        };
        if !valid_name(name) || !Path::new(path).is_absolute() {
            continue;
        }
        let mut m = BTreeMap::new();
        m.insert("name".to_string(), Value::Str(name.to_string()));
        m.insert("path".to_string(), Value::Str(path.to_string()));
        m.insert("jobs".to_string(), Value::Object(job_counts(Path::new(path))));
        m.insert("week_tokens".to_string(), Value::Int(*used.get(name).unwrap_or(&0)));
        rows.push(Value::Object(m));
    }
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("enabled".to_string(), Value::Bool(true));
    root.insert("week_start".to_string(), Value::Int(week_start(now) as i64));
    root.insert("projects".to_string(), Value::Array(rows));
    Value::Object(root)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_week_starts_on_monday_utc() {
        assert_eq!(week_start(1_765_324_800), 1_765_152_000);
        assert_eq!(week_start(1_765_152_000), 1_765_152_000);
        assert_eq!(week_start(1_765_151_999), 1_764_547_200);
    }

    #[test]
    fn the_view_counts_jobs_and_this_weeks_tokens() {
        let home = std::env::temp_dir().join(format!("reins-projects-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        let proj = home.join("a");
        fs::create_dir_all(proj.join(".reins/board")).unwrap();
        fs::write(proj.join(".reins/board/board.json"), r#"{"jobs":[{"id":"x","status":"ready"},{"id":"y","status":"ready"},{"id":"z","status":"done"}]}"#).unwrap();
        let list = format!(r#"{{"projects":[{{"name":"a","path":{:?}}},{{"name":"../bad","path":"/x"}}]}}"#, proj.to_str().unwrap());
        fs::write(home.join("projects.json"), list).unwrap();
        let now = 1_765_324_800u64;
        fs::write(home.join("ledger.jsonl"), format!("{{\"project\":\"a\",\"tokens\":100,\"at\":{}}}\n{{\"project\":\"a\",\"tokens\":7,\"at\":{}}}\nnot json\n", now - 10, 1_765_000_000)).unwrap();
        let view = projects_view(&home, now);
        let rows = view.get("projects").and_then(|p| p.as_array()).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].get("week_tokens").and_then(|v| v.as_i64()), Some(100));
        assert_eq!(rows[0].get("jobs").and_then(|j| j.get("ready")).and_then(|v| v.as_i64()), Some(2));
    }
}
