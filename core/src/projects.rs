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

pub fn valid_name(name: &str) -> bool {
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

pub struct Row {
    pub name: String,
    pub path: PathBuf,
    pub launch: bool,
}

pub fn launch_name(launch: &Path) -> String {
    let raw = launch.file_name().and_then(|n| n.to_str()).unwrap_or("");
    let mut name: String = raw
        .to_ascii_lowercase()
        .chars()
        .map(|c| if c.is_ascii_lowercase() || c.is_ascii_digit() { c } else { '-' })
        .collect();
    name = name.trim_matches('-').to_string();
    name.truncate(41);
    let name = name.trim_matches('-').to_string();
    if valid_name(&name) {
        name
    } else {
        "workshop".to_string()
    }
}

pub fn safe_absolute(path: &str) -> bool {
    let p = Path::new(path);
    p.is_absolute() && !path.contains('\0') && !p.components().any(|c| matches!(c, std::path::Component::ParentDir | std::path::Component::CurDir))
}

pub fn rows(launch: &Path, home: Option<&Path>) -> Vec<Row> {
    let launch_name = launch_name(launch);
    let mut out = vec![Row { name: launch_name.clone(), path: launch.to_path_buf(), launch: true }];
    let Some(home) = home else { return out };
    let list = read_capped(&home.join("projects.json"), MAX_LIST_BYTES).and_then(|t| json::parse(&t).ok());
    let entries = list.as_ref().and_then(|v| v.get("projects")).and_then(|p| p.as_array()).unwrap_or(&[]);
    for entry in entries.iter().take(MAX_PROJECTS) {
        let (Some(name), Some(path)) = (
            entry.get("name").and_then(|v| v.as_str()),
            entry.get("path").and_then(|v| v.as_str()),
        ) else {
            continue;
        };
        if !valid_name(name) || !safe_absolute(path) || name == launch_name || Path::new(path) == launch {
            continue;
        }
        if out.iter().any(|r| r.name == name) {
            continue;
        }
        out.push(Row { name: name.to_string(), path: PathBuf::from(path), launch: false });
    }
    out
}

/// Picks a project by name only. Never accepts a path: the name must be the launch folder's or listed in projects.json.
pub fn resolve(launch: &Path, home: Option<&Path>, name: &str) -> Result<PathBuf, (u16, String)> {
    if !valid_name(name) {
        return Err((400, "project must be a plain name: lowercase letters, digits and dashes".to_string()));
    }
    let row = rows(launch, home)
        .into_iter()
        .find(|r| r.name == name)
        .ok_or((404, format!("no project named {name}")))?;
    let canon = fs::canonicalize(&row.path).map_err(|_| (404, format!("project {name} is not on disk")))?;
    if !canon.is_dir() || (!row.launch && fs::symlink_metadata(canon.join(".git")).is_err()) {
        return Err((404, format!("project {name} is not a git folder")));
    }
    Ok(canon)
}

pub fn projects_view(home: Option<&Path>, launch: &Path, selected: &str, now: u64) -> Value {
    let used = home.map(|h| week_tokens(h, now)).unwrap_or_default();
    let mut out = Vec::new();
    for row in rows(launch, home) {
        let mut m = BTreeMap::new();
        m.insert("name".to_string(), Value::Str(row.name.clone()));
        m.insert("path".to_string(), Value::Str(row.path.to_string_lossy().to_string()));
        m.insert("jobs".to_string(), Value::Object(job_counts(&row.path)));
        m.insert("week_tokens".to_string(), Value::Int(*used.get(&row.name).unwrap_or(&0)));
        m.insert("launch".to_string(), Value::Bool(row.launch));
        m.insert("current".to_string(), Value::Bool(row.name == selected));
        out.push(Value::Object(m));
    }
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("enabled".to_string(), Value::Bool(true));
    root.insert("week_start".to_string(), Value::Int(week_start(now) as i64));
    root.insert("projects".to_string(), Value::Array(out));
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
        let view = projects_view(Some(&home), &home.join("launch"), "a", now);
        let rows = view.get("projects").and_then(|p| p.as_array()).unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].get("launch").and_then(|v| v.as_bool()), Some(true));
        let rows = &rows[1..];
        assert_eq!(rows[0].get("current").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(rows[0].get("week_tokens").and_then(|v| v.as_i64()), Some(100));
        assert_eq!(rows[0].get("jobs").and_then(|j| j.get("ready")).and_then(|v| v.as_i64()), Some(2));
    }

    #[test]
    fn a_project_is_picked_by_name_never_by_path() {
        let home = std::env::temp_dir().join(format!("reins-resolve-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        let launch = home.join("Main Shop");
        let other = home.join("other");
        fs::create_dir_all(launch.join(".git")).unwrap();
        fs::create_dir_all(other.join(".git")).unwrap();
        let list = format!(r#"{{"projects":[{{"name":"other","path":{:?}}},{{"name":"dots","path":"/x/../y"}},{{"name":"rel","path":"other"}}]}}"#, other.to_str().unwrap());
        fs::write(home.join("projects.json"), list).unwrap();
        assert_eq!(launch_name(&launch), "main-shop");
        assert!(resolve(&launch, Some(&home), "main-shop").is_ok());
        assert_eq!(resolve(&launch, Some(&home), "other").unwrap(), fs::canonicalize(&other).unwrap());
        for bad in ["", "..", "../other", "/tmp", "a/b", "Other", "other\0", "%2e%2e", "-x", "other ", "OTHER"] {
            assert_eq!(resolve(&launch, Some(&home), bad).unwrap_err().0, 400, "{bad:?}");
        }
        for unknown in ["dots", "rel", "nope"] {
            assert_eq!(resolve(&launch, Some(&home), unknown).unwrap_err().0, 404, "{unknown}");
        }
        assert!(!safe_absolute("/a/../b") && !safe_absolute("rel") && safe_absolute("/a/b"));
        let _ = fs::remove_dir_all(&home);
    }
}
