use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use crate::json::{self, Value};

const MAX_FILE_BYTES: u64 = 256 * 1024;
const MAX_WORDS: usize = 2000;
const MAX_WORD_CHARS: usize = 400;

#[derive(Debug, Default, Clone, PartialEq)]
pub struct Languages {
    pub plans: Option<String>,
    pub app: Option<String>,
}

pub fn valid_code(code: &str) -> bool {
    let (main, region) = match code.split_once('-') {
        Some((m, r)) => (m, Some(r)),
        None => (code, None),
    };
    let main_ok = (2..=3).contains(&main.len()) && main.bytes().all(|b| b.is_ascii_lowercase());
    let region_ok = region.map_or(true, |r| (2..=4).contains(&r.len()) && r.bytes().all(|b| b.is_ascii_alphanumeric()));
    main_ok && region_ok && code != "en"
}

fn read_small(canon_root: &Path, path: &Path) -> Option<String> {
    let canon = fs::canonicalize(path).ok()?;
    if !canon.starts_with(canon_root) || !canon.is_file() {
        return None;
    }
    if fs::metadata(&canon).ok()?.len() > MAX_FILE_BYTES {
        return None;
    }
    fs::read_to_string(canon).ok()
}

pub fn languages(repo: &Path) -> Languages {
    let Ok(root) = fs::canonicalize(repo) else {
        return Languages::default();
    };
    let Some(text) = read_small(&root, &root.join(".reins").join("settings.json")) else {
        return Languages::default();
    };
    let Ok(val) = json::parse(&text) else {
        return Languages::default();
    };
    let pick = |key: &str| {
        val.get("language")
            .and_then(|l| l.get(key))
            .and_then(|v| v.as_str())
            .filter(|c| valid_code(c))
            .map(str::to_string)
    };
    Languages { plans: pick("plans"), app: pick("app") }
}

pub fn app_words(repo: &Path) -> (Option<String>, BTreeMap<String, Value>) {
    let mut words = BTreeMap::new();
    let Some(code) = languages(repo).app else {
        return (None, words);
    };
    let Ok(root) = fs::canonicalize(repo) else {
        return (Some(code), words);
    };
    let file = root.join(".reins").join("lang").join(format!("app-{code}.json"));
    if let Some(Value::Object(map)) = read_small(&root, &file).and_then(|t| json::parse(&t).ok()) {
        for (k, v) in map.into_iter().take(MAX_WORDS) {
            if let Value::Str(s) = v {
                if k.chars().count() <= MAX_WORD_CHARS && s.chars().count() <= MAX_WORD_CHARS {
                    words.insert(k, Value::Str(s));
                }
            }
        }
    }
    (Some(code), words)
}

pub fn headings(md: &str) -> Vec<String> {
    md.lines()
        .filter_map(|l| l.trim().strip_prefix("## ").map(|h| h.trim().to_string()))
        .collect()
}

pub fn section_at(md: &str, index: usize) -> String {
    let mut seen = 0usize;
    let mut in_sec = false;
    let mut out = Vec::new();
    for line in md.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("## ") {
            if in_sec {
                break;
            }
            in_sec = seen == index;
            seen += 1;
            continue;
        }
        if in_sec && !trimmed.is_empty() {
            out.push(trimmed.to_string());
        }
    }
    out.join(" ")
}

pub fn translated_plan(canon_dir: &Path, code: &str) -> Option<(PathBuf, String)> {
    if !valid_code(code) {
        return None;
    }
    let path = canon_dir.join(format!("plan.{code}.md"));
    let text = read_small(canon_dir, &path)?;
    Some((path, text))
}

pub fn translation_value(english: &str, canon_dir: &Path, code: &str, parts: &[&str]) -> Option<Value> {
    let (_, text) = translated_plan(canon_dir, code)?;
    let english_heads = headings(english);
    if headings(&text).len() != english_heads.len() {
        return None;
    }
    let mut m = BTreeMap::new();
    m.insert("lang".to_string(), Value::Str(code.to_string()));
    let title = text
        .lines()
        .find(|l| l.starts_with("# "))
        .map(|l| l.trim_start_matches("# ").trim().to_string())
        .unwrap_or_default();
    m.insert("title".to_string(), Value::Str(title));
    for part in parts {
        if let Some(i) = english_heads.iter().position(|h| h == part) {
            let key = part.split_whitespace().next().unwrap_or(part).to_lowercase();
            m.insert(key, Value::Str(section_at(&text, i)));
        }
    }
    Some(Value::Object(m))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("reins-lang-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join(".reins").join("lang")).unwrap();
        fs::canonicalize(d).unwrap()
    }

    #[test]
    fn codes_are_short_and_plain() {
        assert!(valid_code("id"));
        assert!(valid_code("pt-BR"));
        assert!(!valid_code("en"));
        assert!(!valid_code("../x"));
        assert!(!valid_code("ID"));
        assert!(!valid_code("idn-toolong9"));
    }

    #[test]
    fn settings_and_words_are_read() {
        let d = tmp("words");
        fs::write(d.join(".reins/settings.json"), r#"{"language": {"plans": "id", "app": "id"}}"#).unwrap();
        fs::write(d.join(".reins/lang/app-id.json"), r#"{"Yes": "Ya", "Bad": 3}"#).unwrap();
        assert_eq!(languages(&d), Languages { plans: Some("id".into()), app: Some("id".into()) });
        let (code, words) = app_words(&d);
        assert_eq!(code.as_deref(), Some("id"));
        assert_eq!(words.get("Yes").and_then(|v| v.as_str()), Some("Ya"));
        assert!(!words.contains_key("Bad"));
    }

    #[test]
    fn a_bad_code_in_settings_is_ignored() {
        let d = tmp("bad");
        fs::write(d.join(".reins/settings.json"), r#"{"language": {"plans": "../../etc", "app": "en"}}"#).unwrap();
        assert_eq!(languages(&d), Languages::default());
    }

    #[test]
    fn translation_sections_line_up_by_position() {
        let d = tmp("plan");
        let en = "# T\n## Ask\nDo it.\n## Risk\nLow.\n";
        fs::write(d.join("plan.id.md"), "# J\n## Permintaan\nLakukan.\n## Risiko\nRendah.\n").unwrap();
        let v = translation_value(en, &d, "id", &["Ask", "Risk"]).unwrap();
        assert_eq!(v.get("ask").and_then(|v| v.as_str()), Some("Lakukan."));
        assert_eq!(v.get("risk").and_then(|v| v.as_str()), Some("Rendah."));
        fs::write(d.join("plan.id.md"), "# J\n## Permintaan\nLakukan.\n").unwrap();
        assert!(translation_value(en, &d, "id", &["Ask"]).is_none());
    }
}
