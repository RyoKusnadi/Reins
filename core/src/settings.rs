use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use crate::json::{self, Value};

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    Plain,
    /// A shell command. It can hold a token, so only "set" is shown.
    Command,
    /// A table of name to value. Only the names are shown.
    Names,
}

const CATALOGUE: &[(&str, Kind, &str)] = &[
    ("language.plans", Kind::Plain, "The language plans are written in."),
    ("language.app", Kind::Plain, "The language this app is shown in."),
    ("main_branch", Kind::Plain, "The branch that finished work is added to."),
    ("autopilot.claude_login", Kind::Plain, "How the builder signs in to Claude. \"token\" uses the saved login token."),
    ("hands.takeover.on", Kind::Plain, "Lets the other AI tool carry on when the first one hits its usage limit."),
    ("hands.takeover.tool", Kind::Plain, "Which AI tool takes over."),
    ("hands.takeover.max_tokens", Kind::Plain, "The most tokens the helper tool may use."),
    ("hands.takeover.max_turns", Kind::Plain, "The most turns the helper tool may take."),
    ("hands.github.on", Kind::Plain, "Sends finished work to GitHub for you to check."),
    ("hands.github.command", Kind::Command, "The command that sends work to GitHub."),
    ("hands.github.base", Kind::Plain, "The GitHub branch the work is compared with."),
    ("hands.github.remote", Kind::Plain, "The GitHub remote the work is pushed to."),
    ("hands.github.asker", Kind::Plain, "Who may ask for a GitHub approval."),
    ("preview.command", Kind::Command, "The command that starts a preview of a finished job."),
    ("preview.hours", Kind::Plain, "How many hours a preview stays open."),
    ("preview.env", Kind::Names, "Names of the settings handed to the preview. The values are hidden."),
    ("release_watch.watch_hours", Kind::Plain, "How long to watch after something is added to your project."),
    ("release_watch.window_minutes", Kind::Plain, "The size of each time slice when counting errors."),
    ("release_watch.min_events", Kind::Plain, "The fewest errors that count as a real problem."),
    ("release_watch.growth", Kind::Plain, "How much faster errors must grow before they count."),
    ("release_watch.errors_command", Kind::Command, "The command that reads the error count."),
    ("release_watch.auto_undo", Kind::Plain, "Takes a change back by itself when errors jump."),
    ("release_watch.confirm_minutes", Kind::Plain, "How long errors must last before an undo."),
    ("release_watch.min_sources", Kind::Plain, "How many separate places must show the error."),
    ("release_watch.cooldown_minutes", Kind::Plain, "The wait between two automatic undos."),
    ("bug_intake.command", Kind::Command, "The command that reads new bug reports."),
    ("bug_intake.authors", Kind::Plain, "The people whose bug reports are trusted."),
    ("bug_intake.crashes", Kind::Plain, "Turns crash reports into jobs."),
    ("bug_intake.daily_cap", Kind::Plain, "The most jobs made from bug reports in a day."),
    ("upkeep.addon_watch.command", Kind::Command, "The command that checks add-ons for known problems."),
    ("upkeep.addon_age.min_days", Kind::Plain, "How old a new add-on version must be before it is allowed."),
    ("upkeep.cleanup.log_days", Kind::Plain, "How many days logs are kept."),
    ("upkeep.cleanup.video_days", Kind::Plain, "How many days videos are kept."),
    ("upkeep.cleanup.purge", Kind::Plain, "Deletes old finished job copies."),
    ("upkeep.cleanup.purge_days", Kind::Plain, "How old a finished job copy must be to be deleted."),
    ("upkeep.cleanup.keep_backups", Kind::Plain, "How many backups are kept."),
    ("upkeep.models.in_use", Kind::Plain, "The AI models this project uses."),
];

const POSTING_MEANING: &str = "The command that posts to this target after you approve.";

fn digs<'a>(root: &'a Value, path: &str) -> Option<&'a Value> {
    path.split('.').try_fold(root, |v, k| v.get(k))
}

/// `https://user:pass@host` becomes `https://***@host`, wherever a URL sits in the text.
fn mask_userinfo(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some(at) = rest.find("://") {
        let (head, tail) = rest.split_at(at + 3);
        out.push_str(head);
        let end = tail.find(|c: char| c.is_whitespace() || c == '"' || c == '\'').unwrap_or(tail.len());
        match tail[..end].rfind('@') {
            Some(i) => {
                out.push_str("***");
                rest = &tail[i..];
            }
            None => rest = tail,
        }
    }
    out.push_str(rest);
    out
}

const SECRET_WORDS: [&str; 11] = ["token", "secret", "password", "passwd", "key", "sig", "auth", "passphrase", "pwd", "credential", "signature"];

fn has_aws_key_id(text: &str) -> bool {
    text.as_bytes().windows(20).any(|w| {
        (w.starts_with(b"AKIA") || w.starts_with(b"ASIA")) && w[4..].iter().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
    }) || ["AKIA", "ASIA"].iter().any(|p| {
        text.match_indices(p).any(|(at, _)| {
            let before_ok = !text[..at].chars().next_back().is_some_and(|c| c.is_ascii_alphanumeric());
            before_ok && text[at + 4..].chars().take_while(|c| c.is_ascii_alphanumeric()).count() >= 4
        })
    })
}

/// `password: x`, `--password x`, `pwd:x` and `Basic <base64>` inside loose text.
fn has_secret_phrase(text: &str) -> bool {
    let low = text.to_ascii_lowercase();
    for word in SECRET_WORDS.iter().copied().chain(["authorization"]) {
        let mut from = 0;
        while let Some(i) = low[from..].find(word) {
            let after = low[from + i + word.len()..].trim_start_matches(['"', '\'']).trim_start_matches([' ', '\t']);
            if (after.starts_with(':') || after.starts_with('=')) && after[1..].trim_start().chars().next().is_some() {
                return true;
            }
            from += i + word.len();
        }
    }
    for word in ["pass", "cookie"] {
        let mut from = 0;
        while let Some(i) = low[from..].find(word) {
            let at = from + i;
            let before_ok = !low[..at].chars().next_back().is_some_and(|c| c.is_ascii_alphanumeric());
            let after = low[at + word.len()..].trim_start_matches([' ', '\t']);
            if before_ok && after.starts_with(':') && after[1..].trim_start().chars().next().is_some() {
                return true;
            }
            from = at + word.len();
        }
    }
    if let Some(i) = low.find("password is ") {
        if low[i + "password is ".len()..].trim_start().chars().next().is_some() {
            return true;
        }
    }
    let mut parts = low.split_whitespace().peekable();
    let mut previous = "";
    let mut password_tool_seen = false;
    while let Some(p) = parts.next() {
        let next = parts.peek().copied();
        if ["mysql", "psql", "sshpass"].iter().any(|t| p.contains(t)) {
            password_tool_seen = true;
        }
        if p.starts_with("--") && next.is_some() && SECRET_WORDS.iter().any(|w| p.contains(w)) && !p.contains('=') {
            return true;
        }
        if next.is_some() && p == "-p" && password_tool_seen {
            return true;
        }
        if previous.contains("mysql") && p.len() > 2 && p.starts_with("-p") {
            return true;
        }
        previous = p;
        if p == "basic" &&parts.clone().next().is_some_and(|v| v.len() >= 8 && v.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '='))) {
            return true;
        }
    }
    false
}

/// A `name=value` piece, in a URL query or loose text, whose name holds a secret word and whose value is not empty.
fn has_secret_assignment(text: &str) -> bool {
    text.split(|c: char| c.is_whitespace() || matches!(c, '&' | '?' | ';' | ',' | '"' | '\'')).any(|piece| {
        piece.split_once('=').is_some_and(|(name, value)| {
            let name = name.to_ascii_lowercase();
            !value.is_empty() && SECRET_WORDS.iter().any(|w| name.contains(w))
        })
    })
}

fn has_secret_inside(text: &str) -> bool {
    if text.to_ascii_lowercase().contains("bearer ") || has_aws_key_id(text) || has_secret_assignment(text) || has_secret_phrase(text) {
        return true;
    }
    for marker in ["ghp_", "gho_", "ghs_", "github_pat_", "sk-", "glpat-", "xoxb-", "xoxp-", "xoxa-", "xoxs-", "xoxr-"] {
        let mut from = 0;
        while let Some(i) = text[from..].find(marker) {
            let at = from + i;
            if !text[..at].chars().next_back().is_some_and(|c| c.is_ascii_alphanumeric()) {
                return true;
            }
            from = at + marker.len();
        }
    }
    let mut run = 0;
    for c in text.chars().chain(std::iter::once(' ')) {
        if c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '+' | '=') {
            run += 1;
            if run >= 32 {
                return true;
            }
        } else {
            run = 0;
        }
    }
    false
}

fn looks_secret(name: &str, text: &str) -> bool {
    let low = name.to_ascii_lowercase();
    if SECRET_WORDS.iter().any(|w| low.contains(w) && *w != "sig") {
        return true;
    }
    has_secret_inside(text)
}

fn shown(path: &str, kind: Kind, value: Option<&Value>) -> (bool, String) {
    let Some(value) = value else { return (false, "Not set".to_string()) };
    let name = path.rsplit('.').next().unwrap_or(path);
    match (kind, value) {
        (Kind::Command, Value::Str(c)) => (!c.trim().is_empty(), if c.trim().is_empty() { "Not set".to_string() } else { "Set. The command is hidden.".to_string() }),
        (Kind::Command, _) => (true, "Set. The command is hidden.".to_string()),
        (Kind::Names, Value::Object(m)) => (!m.is_empty(), if m.is_empty() { "Not set".to_string() } else { format!("{} (values hidden)", m.keys().cloned().collect::<Vec<_>>().join(", ")) }),
        (_, Value::Bool(b)) => (*b, if *b { "On" } else { "Off" }.to_string()),
        (_, Value::Int(n)) => (true, n.to_string()),
        (_, Value::Str(s)) => {
            let masked = mask_userinfo(s);
            if looks_secret(name, &masked) {
                (true, "Set. The value is hidden.".to_string())
            } else {
                (!s.is_empty(), if s.is_empty() { "Not set".to_string() } else { masked.chars().take(80).collect() })
            }
        }
        (_, Value::Array(a)) => (!a.is_empty(), format!("{} listed", a.len())),
        (_, Value::Object(m)) => (!m.is_empty(), format!("{} entries", m.len())),
        _ => (true, "Set".to_string()),
    }
}

fn row(key: &str, meaning: &str, kind: Kind, value: Option<&Value>) -> Value {
    let (set, text) = shown(key, kind, value);
    let mut m = BTreeMap::new();
    m.insert("key".to_string(), Value::Str(key.to_string()));
    m.insert("meaning".to_string(), Value::Str(meaning.to_string()));
    m.insert("value".to_string(), Value::Str(text));
    m.insert("set".to_string(), Value::Bool(set));
    Value::Object(m)
}

fn leaves(prefix: &str, v: &Value, out: &mut Vec<String>) {
    match v {
        Value::Object(m) if !m.is_empty() && !prefix.ends_with("env") => {
            for (k, child) in m {
                leaves(&if prefix.is_empty() { k.clone() } else { format!("{prefix}.{k}") }, child, out);
            }
        }
        _ => out.push(prefix.to_string()),
    }
}

fn read_json_file(path: &Path) -> Option<Value> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_file() || meta.len() > 65536 {
        return None;
    }
    json::parse(&fs::read_to_string(path).ok()?).ok()
}

fn xml_after<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    let at = text.find(&format!("<key>{key}</key>"))? + key.len() + 11;
    Some(&text[at..])
}

fn xml_string(text: &str, key: &str) -> Option<String> {
    let rest = xml_after(text, key)?;
    let start = rest.find("<string>")? + 8;
    let end = rest.find("</string>")?;
    (start <= end).then(|| rest[start..end].trim().to_string())
}

fn xml_int(text: &str, key: &str) -> Option<u32> {
    let rest = xml_after(text, key)?;
    let start = rest.find("<integer>")? + 9;
    let end = rest.find("</integer>")?;
    (start <= end).then(|| rest[start..end].trim().parse().ok()).flatten()
}

fn clock(h: u32, m: u32) -> String {
    format!("{h:02}:{m:02}")
}

fn timer_row(file: &str, text: &str, now: (u32, u32)) -> Value {
    let label = xml_string(text, "Label").unwrap_or_else(|| file.to_string());
    let (schedule, next) = if let Some(every) = xml_int(text, "StartInterval") {
        (format!("Every {every} seconds"), format!("Within {every} seconds"))
    } else if let (Some(h), Some(m)) = (xml_int(text, "Hour"), xml_int(text, "Minute")) {
        if let Some(day) = xml_int(text, "Weekday") {
            let name = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"].get(day as usize).copied().unwrap_or("one day a week");
            (format!("Every {name} at {}", clock(h, m)), format!("Next {name} at {}", clock(h, m)))
        } else {
            let later_today = (h, m) > now;
            (format!("Every day at {}", clock(h, m)), format!("{} at {}", if later_today { "Today" } else { "Tomorrow" }, clock(h, m)))
        }
    } else {
        ("No schedule found".to_string(), "Unknown".to_string())
    };
    let mut m = BTreeMap::new();
    m.insert("label".to_string(), Value::Str(label));
    m.insert("file".to_string(), Value::Str(file.to_string()));
    m.insert("schedule".to_string(), Value::Str(schedule));
    m.insert("next".to_string(), Value::Str(next));
    Value::Object(m)
}

const MAX_PLISTS: usize = 50;

fn timers(home: &Path, now: (u32, u32)) -> Vec<Value> {
    let dir = home.join("Library").join("LaunchAgents");
    let mut names: Vec<String> = fs::read_dir(&dir)
        .map(|rd| rd.flatten().filter_map(|e| e.file_name().to_str().map(str::to_string)).collect())
        .unwrap_or_default();
    names.retain(|n| n.starts_with("com.reins.") && n.ends_with(".plist"));
    names.sort();
    names
        .iter()
        .take(MAX_PLISTS)
        .filter_map(|n| {
            let meta = fs::symlink_metadata(dir.join(n)).ok()?;
            if !meta.is_file() || meta.len() > 65536 {
                return None;
            }
            Some(timer_row(n, &fs::read_to_string(dir.join(n)).ok()?, now))
        })
        .collect()
}

fn setup_row(name: &str, set: bool, how: &str) -> Value {
    let mut m = BTreeMap::new();
    m.insert("name".to_string(), Value::Str(name.to_string()));
    m.insert("set".to_string(), Value::Bool(set));
    m.insert("how".to_string(), Value::Str(how.to_string()));
    Value::Object(m)
}

/// A read-only view of `.reins/settings.json`, the timers and what is set up. No secret value is ever returned.
pub fn settings_view(repo: &Path, home: &Path, now: (u32, u32)) -> Value {
    let settings = read_json_file(&repo.join(".reins").join("settings.json")).unwrap_or(Value::Object(BTreeMap::new()));
    let mut keys: Vec<Value> = CATALOGUE.iter().map(|(k, kind, meaning)| row(k, meaning, *kind, digs(&settings, k))).collect();
    if let Some(Value::Object(targets)) = digs(&settings, "posting.targets") {
        for (name, target) in targets {
            keys.push(row(&format!("posting.targets.{name}.command"), POSTING_MEANING, Kind::Command, target.get("command")));
        }
    }
    let approvers = read_json_file(&repo.join(".reins").join("approvers.json"));
    let count = match &approvers {
        Some(Value::Array(a)) => a.len(),
        Some(Value::Object(m)) => m.len(),
        _ => 0,
    };
    let listed = Value::Str(format!("{count} listed"));
    keys.push(row("approvers", "People who must say yes before a risky job is added. Kept in .reins/approvers.json.", Kind::Plain, (count > 0).then_some(&listed)));
    let mut known: Vec<String> = CATALOGUE.iter().map(|(k, _, _)| k.to_string()).collect();
    known.push("posting".to_string());
    let mut all = Vec::new();
    leaves("", &settings, &mut all);
    for path in all.iter().filter(|p| !p.is_empty() && !p.starts_with("posting.") && !known.contains(p)) {
        keys.push(row(path, "Not in the list of known settings.", Kind::Plain, digs(&settings, path)));
    }
    let github = digs(&settings, "hands.github.on").and_then(|v| v.as_bool()).unwrap_or(false)
        && digs(&settings, "hands.github.command").and_then(|v| v.as_str()).is_some_and(|c| !c.trim().is_empty());
    let phone = read_json_file(&repo.join(".reins").join("phone.json"));
    let phone_set = phone.as_ref().is_some_and(|p| ["alert", "chat"].iter().all(|k| p.get(k).and_then(|v| v.as_str()).is_some_and(|s| !s.is_empty())));
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("keys".to_string(), Value::Array(keys));
    root.insert("timers".to_string(), Value::Array(timers(home, now)));
    root.insert(
        "setup".to_string(),
        Value::Array(vec![
            setup_row("Phone alerts", phone_set, if phone_set { "Alerts and chat are set up." } else { "Not set up. Ask the phone recipe to set it up." }),
            setup_row("GitHub", github, if github { "Finished work can go to GitHub." } else { "Not set up." }),
        ]),
    );
    Value::Object(root)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("reins-settings-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join(".reins")).unwrap();
        d
    }

    fn find<'a>(view: &'a Value, key: &str) -> &'a Value {
        view.get("keys").unwrap().as_array().unwrap().iter().find(|r| r.get("key").and_then(|k| k.as_str()) == Some(key)).unwrap_or_else(|| panic!("no row for {key}"))
    }

    #[test]
    fn every_key_in_the_file_gets_a_row_and_no_secret_leaks() {
        let d = repo("keys");
        fs::write(
            d.join(".reins/settings.json"),
            r#"{"language":{"plans":"id"},"hands":{"github":{"on":true,"command":"gh pr create --token ghp_SECRET123","base":"main"}},"preview":{"command":"serve --key abc","env":{"API_TOKEN":"hunter2hunter2"}},"autopilot":{"claude_login":"token"},"odd":{"thing":3,"api_key":"zzz"},"posting":{"targets":{"blog":{"command":"post.sh tok_ABC"}}}}"#,
        )
        .unwrap();
        let view = settings_view(&d, &d, (0, 0));
        let text = view.to_pretty_string();
        for secret in ["ghp_SECRET123", "hunter2hunter2", "abc", "tok_ABC", "zzz"] {
            assert!(!text.contains(secret), "{secret} leaked");
        }
        assert_eq!(find(&view, "language.plans").get("value").unwrap().as_str(), Some("id"));
        assert_eq!(find(&view, "hands.github.on").get("value").unwrap().as_str(), Some("On"));
        assert_eq!(find(&view, "hands.github.command").get("value").unwrap().as_str(), Some("Set. The command is hidden."));
        assert_eq!(find(&view, "preview.env").get("value").unwrap().as_str(), Some("API_TOKEN (values hidden)"));
        assert_eq!(find(&view, "odd.thing").get("meaning").unwrap().as_str(), Some("Not in the list of known settings."));
        assert_eq!(find(&view, "odd.api_key").get("value").unwrap().as_str(), Some("Set. The value is hidden."));
        assert_eq!(find(&view, "posting.targets.blog.command").get("set").unwrap().as_bool(), Some(true));
        assert_eq!(find(&view, "main_branch").get("value").unwrap().as_str(), Some("Not set"));
        for row in view.get("keys").unwrap().as_array().unwrap() {
            assert!(!row.get("meaning").unwrap().as_str().unwrap().is_empty());
        }
    }

    #[test]
    fn timers_come_from_the_launch_agents_folder_with_the_next_run() {
        let d = repo("timers");
        let agents = d.join("Library/LaunchAgents");
        fs::create_dir_all(&agents).unwrap();
        fs::write(agents.join("com.reins.night.plist"), "<plist><dict><key>Label</key><string>com.reins.night</string><key>StartCalendarInterval</key><array><dict><key>Hour</key><integer>2</integer><key>Minute</key><integer>30</integer></dict></array></dict></plist>").unwrap();
        fs::write(agents.join("com.reins.phone.plist"), "<plist><dict><key>Label</key><string>com.reins.phone</string><key>StartInterval</key><integer>60</integer></dict></plist>").unwrap();
        fs::write(agents.join("com.other.thing.plist"), "<plist><dict><key>Label</key><string>x</string></dict></plist>").unwrap();
        let early = settings_view(&d, &d, (1, 0));
        let late = settings_view(&d, &d, (23, 0));
        let at = |v: &Value, i: usize, k: &str| v.get("timers").unwrap().as_array().unwrap()[i].get(k).unwrap().as_str().unwrap().to_string();
        assert_eq!(early.get("timers").unwrap().as_array().unwrap().len(), 2);
        assert_eq!(at(&early, 0, "schedule"), "Every day at 02:30");
        assert_eq!(at(&early, 0, "next"), "Today at 02:30");
        assert_eq!(at(&late, 0, "next"), "Tomorrow at 02:30");
        assert_eq!(at(&early, 1, "schedule"), "Every 60 seconds");
    }

    #[test]
    fn a_token_inside_a_value_or_a_url_is_hidden() {
        let d = repo("urltoken");
        fs::write(
            d.join(".reins/settings.json"),
            r#"{"main_branch":"https://user:ghp_PLANTED1234567890@github.com/o/r.git","hands":{"github":{"base":"see https://bob:pw9@host.example/x and keep"}},"odd":{"a":"x github_pat_ABCDEF y","b":"use sk-live123 now","c":"to xoxb-1-2 ok","d":"hex 0123456789abcdef0123456789abcdef0123 end","e":"b64 QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo= end"}}"#,
        )
        .unwrap();
        let text = settings_view(&d, &d, (0, 0)).to_pretty_string();
        for secret in ["ghp_PLANTED", "bob:pw9", "user:", "github_pat_", "sk-live", "xoxb", "0123456789abcdef0123", "QUJDREVG"] {
            assert!(!text.contains(secret), "{secret} leaked: {text}");
        }
        assert_eq!(mask_userinfo("https://user:pass@host/x"), "https://***@host/x");
    }

    #[test]
    fn short_secrets_of_every_kind_are_hidden() {
        let d = repo("short");
        fs::write(
            d.join(".reins/settings.json"),
            r#"{"odd":{"a":"Authorization: Bearer abc123def","b":"bearer zz9","c":"id AKIAIOSFODNN7EXAMPLE end","d":"https://x.example/y?token=abc12345","e":"https://x.example/y?a=1&key=short9","f":"https://x.example/y?secret=s3cr3tval","g":"https://x.example/y?password=hunter2","h":"https://x.example/y?sig=sigval77","i":"https://x.example/y?auth=authval88","j":"run with password=hunter3 now","k":"https://u:pa/ss9word@host.example/x","m":"harmless","session_token":"tok11","client_secret":"sec22","db_password":"pw33","signing_key":"key44","auth_header":"auth55","apiKEY":"key66","n":"password: hunter4","o":"run --password hunter5 now","p":"Authorization: Basic dXNlcjpwYXNz","q":"id ASIAIOSFODNN7EXAMPLE end","passphrase":"pp77","my_pwd":"pw88","user_credential":"cr99","request_signature":"sg00","r":"login pwd:hunter6","s1":"curl x-api-key: kv11 now","s2":"apikey: kv12 end","s3":"auth: kv13 end","s4":"credential: kv14 end","s5":"{\"password\":\"kv15\"}","s6":"Authorization: Token kv16","s7":"run --api-key kv17 now","s8":"mysql -p kv18","s9":"id glpat-kv19 end","s10":"id ghp_kv20 end","s11":"id github_pat_kv21 end","s12":"id sk-kv22 end","s13":"id xoxb-kv23 end","s14":"id AKIAZ9kv24 end","s15":"id ASIAQ7kv25 end","s16":"signature: kv26 end"}}"#,
        )
        .unwrap();
        let text = settings_view(&d, &d, (0, 0)).to_pretty_string();
        for secret in [
            "abc123def", "zz9", "AKIAIOSFODNN7EXAMPLE", "abc12345", "short9", "s3cr3tval", "hunter2", "sigval77", "authval88", "hunter3", "ss9word", "pa/", "tok11", "sec22", "pw33", "key44", "auth55", "key66", "hunter4", "hunter5", "dXNlcjpwYXNz", "ASIAIOSFODNN7EXAMPLE", "pp77", "pw88", "cr99", "sg00", "hunter6", "kv11", "kv12", "kv13", "kv14", "kv15", "kv16", "kv17", "kv18", "kv19", "kv20", "kv21", "kv22", "kv23", "kv24", "kv25", "kv26",
        ] {
            assert!(!text.contains(secret), "{secret} leaked: {text}");
        }
        assert!(text.contains("harmless"));
    }

    #[test]
    fn loose_text_masking_hides_the_right_things() {
        for hidden in ["pass: x1", "login pass:x1", "the password is x1", "Cookie: sid=x1", "Set-Cookie: sid=x1; Path=/", "mysql -p x1", "psql -p x1", "mysqldump -p x1", "sshpass -p x1 ssh h", "run mysql -u r -p x1"] {
            assert!(has_secret_phrase(hidden), "{hidden} was shown");
        }
        for shown in ["mkdir -p dir", "node -p expr", "bypass: yes", "the password rules"] {
            assert!(!has_secret_phrase(shown), "{shown} was hidden");
        }
    }

    #[test]
    fn a_weekday_plist_shows_the_day_and_the_folder_is_capped() {
        let d = repo("weekday");
        let agents = d.join("Library/LaunchAgents");
        fs::create_dir_all(&agents).unwrap();
        fs::write(agents.join("com.reins.week.plist"), "<plist><dict><key>Label</key><string>com.reins.week</string><key>StartCalendarInterval</key><dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>2</integer><key>Minute</key><integer>30</integer></dict></dict></plist>").unwrap();
        let view = settings_view(&d, &d, (1, 0));
        let row = &view.get("timers").unwrap().as_array().unwrap()[0];
        assert_eq!(row.get("schedule").unwrap().as_str(), Some("Every Monday at 02:30"));
        assert!(row.get("next").unwrap().as_str().unwrap().contains("Monday"));
        for i in 0..80 {
            fs::write(agents.join(format!("com.reins.n{i:02}.plist")), "<plist><dict><key>StartInterval</key><integer>60</integer></dict></plist>").unwrap();
        }
        fs::write(agents.join("com.reins.zbig.plist"), format!("<plist>{}</plist>", " ".repeat(70000))).unwrap();
        assert_eq!(settings_view(&d, &d, (1, 0)).get("timers").unwrap().as_array().unwrap().len(), 50);
    }

    #[test]
    fn phone_and_github_report_whether_they_are_set_up() {
        let d = repo("setup");
        let none = settings_view(&d, &d, (0, 0));
        let flags = |v: &Value| v.get("setup").unwrap().as_array().unwrap().iter().map(|r| r.get("set").unwrap().as_bool().unwrap()).collect::<Vec<_>>();
        assert_eq!(flags(&none), vec![false, false]);
        fs::write(d.join(".reins/phone.json"), r#"{"alert":"a","chat":"b"}"#).unwrap();
        fs::write(d.join(".reins/settings.json"), r#"{"hands":{"github":{"on":true,"command":"gh"}}}"#).unwrap();
        assert_eq!(flags(&settings_view(&d, &d, (0, 0))), vec![true, true]);
    }
}
