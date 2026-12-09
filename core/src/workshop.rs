use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use crate::job_page::{clip_text, read_inside_with};
use crate::json::Value;

const WORKSHOP_EXTENSIONS: &[&str] = &["md", "sh", "log"];
const RULE_SECTIONS: &[&str] = &["Stop and ask a human", "Tripwires"];
const MAX_LESSONS: usize = 200;
const MAX_LISTED: usize = 200;

fn read(canon_repo: &Path, rel: &Path) -> Option<String> {
    read_inside_with(canon_repo, rel, WORKSHOP_EXTENSIONS)
}

fn obj(pairs: Vec<(&str, Value)>) -> Value {
    Value::Object(pairs.into_iter().map(|(k, v)| (k.to_string(), v)).collect::<BTreeMap<_, _>>())
}

fn s(text: &str) -> Value {
    Value::Str(clip_text(text))
}

fn plain(text: &str) -> String {
    text.replace("**", "").replace('`', "")
}

fn sorted_names(dir: &Path, keep: impl Fn(&fs::DirEntry) -> Option<String>) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(dir).map(|rd| rd.flatten().filter_map(|e| keep(&e)).collect()).unwrap_or_default();
    names.sort();
    names.truncate(MAX_LISTED);
    names
}

fn safe_name(name: &str) -> bool {
    !name.is_empty() && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

pub fn frontmatter_field(md: &str, field: &str) -> String {
    let mut lines = md.lines();
    if lines.next().map(str::trim) != Some("---") {
        return String::new();
    }
    let prefix = format!("{field}:");
    lines
        .take_while(|l| l.trim() != "---")
        .find_map(|l| l.strip_prefix(&prefix).map(|v| v.trim().trim_matches('"').to_string()))
        .unwrap_or_default()
}

fn playbook(canon_repo: &Path) -> Vec<Value> {
    let skills = Path::new(".agents").join("skills");
    sorted_names(&canon_repo.join(&skills), |e| {
        let name = e.file_name().into_string().ok()?;
        (safe_name(&name) && e.path().is_dir()).then_some(name)
    })
    .into_iter()
    .filter_map(|name| {
        let md = read(canon_repo, &skills.join(&name).join("SKILL.md"))?;
        let title = frontmatter_field(&md, "name");
        Some(obj(vec![
            ("name", s(if title.is_empty() { &name } else { &title })),
            ("description", s(&frontmatter_field(&md, "description"))),
            ("folder", s(&format!(".agents/skills/{name}/"))),
        ]))
    })
    .collect()
}

pub fn split_lesson(line: &str) -> Option<(String, String, String)> {
    let rest = line.trim().strip_prefix("- ")?;
    let (head, text) = rest.split_once(": ")?;
    let (date, job) = head.split_once(", ")?;
    let date_ok = date.len() == 10 && date.chars().enumerate().all(|(i, c)| if i == 4 || i == 7 { c == '-' } else { c.is_ascii_digit() });
    date_ok.then(|| (date.to_string(), job.trim().to_string(), text.trim().to_string()))
}

fn lessons(canon_repo: &Path) -> Vec<Value> {
    let text = read(canon_repo, Path::new("memory/lessons.md")).unwrap_or_default();
    let mut found: Vec<(usize, (String, String, String))> = text.lines().filter_map(split_lesson).enumerate().collect();
    found.sort_by(|(ia, a), (ib, b)| b.0.cmp(&a.0).then(ib.cmp(ia)));
    found
        .into_iter()
        .take(MAX_LESSONS)
        .map(|(_, (date, job, text))| obj(vec![("date", s(&date)), ("job", s(&plain(&job))), ("text", s(&plain(&text)))]))
        .collect()
}

pub fn first_comment(script: &str) -> String {
    script
        .lines()
        .skip_while(|l| l.starts_with("#!"))
        .take_while(|l| l.starts_with('#') || l.trim().is_empty())
        .find_map(|l| l.strip_prefix('#').map(str::trim).filter(|t| !t.is_empty()))
        .unwrap_or("")
        .to_string()
}

pub fn last_results(log: &str) -> BTreeMap<String, (String, String)> {
    let mut results = BTreeMap::new();
    let mut current: Option<(String, String, String)> = None;
    let finish = |c: Option<(String, String, String)>, results: &mut BTreeMap<String, (String, String)>| {
        if let Some((name, result, detail)) = c {
            results.insert(name, (result, detail));
        }
    };
    for line in log.lines() {
        if let Some(head) = line.strip_prefix("== ").and_then(|h| h.strip_suffix(')')) {
            if let Some((name, code)) = head.split_once(" (exit ") {
                finish(current.take(), &mut results);
                let result = if code == "0" { "pass" } else { "fail" };
                current = Some((name.to_string(), result.to_string(), String::new()));
                continue;
            }
        }
        if let Some(c) = current.as_mut() {
            if !line.trim().is_empty() {
                c.2 = line.trim().to_string();
            }
        }
    }
    finish(current, &mut results);
    results
}

fn checks(canon_repo: &Path) -> Vec<Value> {
    let log = read(canon_repo, Path::new("checks/last.log")).map(|l| last_results(&l)).unwrap_or_default();
    sorted_names(&canon_repo.join("checks"), |e| {
        let name = e.file_name().into_string().ok()?;
        let stem = name.strip_suffix(".sh")?;
        safe_name(stem).then(|| stem.to_string())
    })
    .into_iter()
    .map(|name| {
        let proves = read(canon_repo, &Path::new("checks").join(format!("{name}.sh"))).map(|t| first_comment(&t)).unwrap_or_default();
        let (result, detail) = log.get(&name).cloned().unwrap_or_else(|| ("not run".to_string(), String::new()));
        obj(vec![("name", s(&name)), ("proves", s(&proves)), ("result", s(&result)), ("detail", s(&detail))])
    })
    .collect()
}

fn list_item(line: &str) -> Option<&str> {
    if let Some(item) = line.strip_prefix("- ") {
        return Some(item);
    }
    let (num, item) = line.split_once(". ")?;
    (!num.is_empty() && num.chars().all(|c| c.is_ascii_digit())).then_some(item)
}

pub fn rule_groups(agents_md: &str) -> Vec<Value> {
    let mut groups: Vec<(String, String, Vec<String>)> = Vec::new();
    let mut section: Option<String> = None;
    let mut lead = String::new();
    for line in agents_md.lines() {
        if let Some(heading) = line.strip_prefix("## ") {
            section = RULE_SECTIONS.contains(&heading.trim()).then(|| heading.trim().to_string());
            lead.clear();
            continue;
        }
        let Some(heading) = &section else { continue };
        if line.trim().is_empty() || line.starts_with(' ') {
            continue;
        }
        match list_item(line) {
            Some(item) => match groups.last_mut() {
                Some((h, l, items)) if h == heading && *l == lead => items.push(plain(item)),
                _ => groups.push((heading.clone(), lead.clone(), vec![plain(item)])),
            },
            None => lead = plain(line.trim()),
        }
    }
    groups
        .into_iter()
        .map(|(heading, lead, items)| obj(vec![("heading", s(&heading)), ("lead", s(&lead)), ("items", Value::Array(items.iter().map(|i| s(i)).collect()))]))
        .collect()
}

pub fn workshop(repo: &Path) -> Result<Value, String> {
    let canon_repo: PathBuf = fs::canonicalize(repo).map_err(|e| format!("can't read the repo: {e}"))?;
    let rules = read(&canon_repo, Path::new("AGENTS.md")).map(|t| rule_groups(&t)).unwrap_or_default();
    Ok(obj(vec![
        ("ok", Value::Bool(true)),
        ("playbook", Value::Array(playbook(&canon_repo))),
        ("lessons", Value::Array(lessons(&canon_repo))),
        ("checks", Value::Array(checks(&canon_repo))),
        ("rules", Value::Array(rules)),
    ]))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_repo(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("reins-workshop-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        fs::canonicalize(&dir).unwrap()
    }

    fn list<'a>(v: &'a Value, key: &str) -> &'a [Value] {
        v.get(key).unwrap().as_array().unwrap()
    }

    fn field(v: &Value, key: &str) -> String {
        v.get(key).unwrap().as_str().unwrap().to_string()
    }

    #[test]
    fn empty_repo_gives_empty_lists() {
        let repo = temp_repo("empty");
        let w = workshop(&repo).unwrap();
        for key in ["playbook", "lessons", "checks", "rules"] {
            assert!(list(&w, key).is_empty(), "{key}");
        }
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn reads_the_four_lists() {
        let repo = temp_repo("full");
        fs::create_dir_all(repo.join(".agents/skills/captain")).unwrap();
        fs::create_dir_all(repo.join(".agents/skills/broken")).unwrap();
        fs::create_dir_all(repo.join("checks")).unwrap();
        fs::create_dir_all(repo.join("memory")).unwrap();
        fs::write(repo.join(".agents/skills/captain/SKILL.md"), "---\nname: captain\ndescription: Leads a job.\n---\n# Captain\n").unwrap();
        fs::write(repo.join(".agents/skills/broken/SKILL.md"), "no frontmatter <script>").unwrap();
        fs::write(
            repo.join("memory/lessons.md"),
            "# Lessons\n\n- 2026-12-05, old: first `thing`.\n- not a lesson\n- 2026-12-08, new: **second**.\n- 2026-12-08, newer: third.\n",
        )
        .unwrap();
        fs::write(repo.join("checks/folders.sh"), "#!/usr/bin/env bash\n# Every folder in the rulebook exists.\nexit 0\n").unwrap();
        fs::write(repo.join("checks/plain.sh"), "#!/usr/bin/env bash\nset -eu\n# not first\n").unwrap();
        fs::write(repo.join("checks/fresh.sh"), "exit 0\n").unwrap();
        fs::write(repo.join("checks/last.log"), "== folders (exit 0)\nfolders ok\n\n== plain (exit 1)\nsomething\nmissing thing\n\n").unwrap();
        fs::write(
            repo.join("AGENTS.md"),
            "# Rules\n\n## Tripwires\n\nThey block:\n\n- writing in `main`\n- sudo\n\n## Stop and ask a human\n\nStop only for these:\n\n1. **Stuck**: three rounds.\n2. Undo.\n\nThese need a yes:\n\n- deleting data\n\n## How to work\n\n- small steps\n",
        )
        .unwrap();

        let w = workshop(&repo).unwrap();
        let play = list(&w, "playbook");
        assert_eq!(play.len(), 2);
        assert_eq!(field(&play[0], "name"), "broken");
        assert_eq!(field(&play[0], "description"), "");
        assert_eq!(field(&play[1], "description"), "Leads a job.");
        assert_eq!(field(&play[1], "folder"), ".agents/skills/captain/");

        let les = list(&w, "lessons");
        let jobs: Vec<String> = les.iter().map(|l| field(l, "job")).collect();
        assert_eq!(jobs, ["newer", "new", "old"]);
        assert_eq!(field(&les[1], "text"), "second.");
        assert_eq!(field(&les[2], "text"), "first thing.");

        let chk = list(&w, "checks");
        let row = |n: &str| chk.iter().find(|c| field(c, "name") == n).unwrap().clone();
        assert_eq!(field(&row("folders"), "proves"), "Every folder in the rulebook exists.");
        assert_eq!(field(&row("folders"), "result"), "pass");
        assert_eq!(field(&row("plain"), "proves"), "");
        assert_eq!(field(&row("plain"), "result"), "fail");
        assert_eq!(field(&row("plain"), "detail"), "missing thing");
        assert_eq!(field(&row("fresh"), "result"), "not run");

        let rules = list(&w, "rules");
        assert_eq!(rules.len(), 3);
        assert_eq!(field(&rules[0], "lead"), "They block:");
        assert_eq!(list(&rules[0], "items")[0].as_str(), Some("writing in main"));
        assert_eq!(field(&rules[1], "heading"), "Stop and ask a human");
        assert_eq!(list(&rules[1], "items")[0].as_str(), Some("Stuck: three rounds."));
        assert_eq!(field(&rules[2], "lead"), "These need a yes:");
        let _ = fs::remove_dir_all(&repo);
    }

    #[test]
    fn escaping_symlinks_are_skipped() {
        let repo = temp_repo("walls");
        let outside = repo.with_extension("outside");
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("AGENTS.md"), "## Tripwires\n\n- outside\n").unwrap();
        std::os::unix::fs::symlink(outside.join("AGENTS.md"), repo.join("AGENTS.md")).unwrap();
        fs::create_dir_all(repo.join(".agents/skills")).unwrap();
        std::os::unix::fs::symlink(&outside, repo.join(".agents/skills/away")).unwrap();
        fs::write(outside.join("SKILL.md"), "---\nname: away\n---\n").unwrap();
        let w = workshop(&repo).unwrap();
        assert!(list(&w, "rules").is_empty());
        assert!(list(&w, "playbook").is_empty());
        let _ = fs::remove_dir_all(&repo);
        let _ = fs::remove_dir_all(&outside);
    }
}
