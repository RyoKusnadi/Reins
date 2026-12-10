use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};

use crate::json::{self, Value};

const CHECKS_TIMEOUT_SECS: u64 = 600;
const SECRETS_TIMEOUT_SECS: u64 = 10;
const BREW_JAVA: [&str; 2] = [
    "/opt/homebrew/opt/openjdk@25/bin/java",
    "/usr/local/opt/openjdk@25/bin/java",
];

static CHECKS_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Settings file that switches each tool's tripwire plug on, and the connector it must run.
/// Kept in step with PLUGS in .agents/skills/hands/hands_common.py (checks/app-setup.sh compares them).
pub const PLUGS: [(&str, &str, &str); 6] = [
    ("claude", ".claude/settings.json", "tripwires/connectors/claude_code.py"),
    ("agy", ".agents/hooks.json", "tripwires/connectors/antigravity.py"),
    ("codex", ".codex/hooks.json", "tripwires/connectors/codex.py"),
    ("cursor", ".cursor/hooks.json", "tripwires/connectors/cursor.py"),
    ("copilot", ".github/hooks/reins.json", "tripwires/connectors/copilot.py"),
    ("opencode", ".opencode/plugins/reins.js", "tripwires/connectors/opencode.py"),
];

pub fn plug_is_on(repo: &Path, tool: &str) -> bool {
    let Some((_, config, connector)) = PLUGS.iter().find(|(t, _, _)| *t == tool) else {
        return false;
    };
    let path = repo.join(config);
    let Ok(meta) = fs::symlink_metadata(&path) else {
        return false;
    };
    if !meta.is_file() || !repo.join(connector).is_file() {
        return false;
    }
    fs::read_to_string(&path).map(|t| t.contains(connector)).unwrap_or(false)
}

fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path)
        .map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

fn on_path(name: &str) -> Option<PathBuf> {
    let paths = std::env::var_os("PATH")?;
    std::env::split_paths(&paths)
        .map(|dir| dir.join(name))
        .find(|candidate| is_executable_file(candidate))
}

fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from)
}

fn find_java() -> Option<PathBuf> {
    if let Some(custom) = std::env::var_os("REINS_JAVA") {
        let custom = PathBuf::from(custom);
        if is_executable_file(&custom) {
            return Some(custom);
        }
    }
    on_path("java").or_else(|| BREW_JAVA.iter().map(PathBuf::from).find(|p| is_executable_file(p)))
}

fn find_jar() -> PathBuf {
    match std::env::var_os("REINS_TLA_JAR") {
        Some(jar) if !jar.is_empty() => PathBuf::from(jar),
        _ => home_dir().unwrap_or_default().join(".reins").join("tools").join("tla2tools.jar"),
    }
}

fn node_modules() -> PathBuf {
    if let Some(dir) = std::env::var_os("REINS_NODE_MODULES") {
        return PathBuf::from(dir);
    }
    let nvm = home_dir().unwrap_or_default().join(".nvm").join("versions").join("node");
    fs::read_dir(&nvm)
        .ok()
        .and_then(|dirs| {
            let mut versions: Vec<PathBuf> = dirs.filter_map(|d| d.ok()).map(|d| d.path()).collect();
            versions.sort();
            versions.pop()
        })
        .map(|v| v.join("lib").join("node_modules"))
        .unwrap_or_else(|| nvm.join("none"))
}

fn read_settings(repo: &Path) -> Option<Value> {
    let path = repo.join(".reins").join("settings.json");
    let meta = fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() || meta.len() > 256 * 1024 {
        return None;
    }
    json::parse(&fs::read_to_string(path).ok()?).ok()
}

struct Item {
    id: &'static str,
    label: &'static str,
    state: &'static str,
    required: bool,
    detail: String,
    command: Option<String>,
    hint: Option<String>,
    file: Option<&'static str>,
    guard: Option<bool>,
}

impl Item {
    fn new(id: &'static str, label: &'static str, ok: bool, required: bool) -> Item {
        Item {
            id,
            label,
            state: if ok { "ok" } else { "missing" },
            required,
            detail: String::new(),
            command: None,
            hint: None,
            file: None,
            guard: None,
        }
    }

    fn detail(mut self, text: &str) -> Item {
        self.detail = text.to_string();
        self
    }

    fn command(mut self, text: &str) -> Item {
        self.command = Some(text.to_string());
        self
    }

    fn hint(mut self, text: &str) -> Item {
        self.hint = Some(text.to_string());
        self
    }

    fn to_value(&self) -> Value {
        let mut m = BTreeMap::new();
        m.insert("id".to_string(), Value::Str(self.id.to_string()));
        m.insert("label".to_string(), Value::Str(self.label.to_string()));
        m.insert("state".to_string(), Value::Str(self.state.to_string()));
        m.insert("required".to_string(), Value::Bool(self.required));
        m.insert("detail".to_string(), Value::Str(self.detail.clone()));
        if let Some(c) = &self.command {
            m.insert("command".to_string(), Value::Str(c.clone()));
        }
        if let Some(h) = &self.hint {
            m.insert("hint".to_string(), Value::Str(h.clone()));
        }
        if let Some(f) = self.file {
            m.insert("file".to_string(), Value::Str(f.to_string()));
        }
        if let Some(g) = self.guard {
            m.insert("guard".to_string(), Value::Bool(g));
        }
        Value::Object(m)
    }
}

fn plug_file(tool: &str) -> &'static str {
    PLUGS.iter().find(|(t, _, _)| *t == tool).map(|(_, f, _)| *f).unwrap_or("")
}

fn claude_state(repo: &Path, hands_on: bool, item: &mut Item) {
    let token_login = read_settings(repo)
        .and_then(|s| s.get("autopilot").and_then(|a| a.get("claude_login")).and_then(|v| v.as_str()).map(String::from))
        .as_deref()
        == Some("token");
    if !hands_on || !token_login {
        item.state = "not_checked";
        item.detail = "Installed. Sign-in is not checked here: it needs a human session.".to_string();
        return;
    }
    let secrets = repo.join(".agents").join("skills").join("secrets").join("secrets");
    let mut cmd = Command::new(secrets);
    cmd.arg("has").arg("claude-oauth-token").current_dir(repo);
    match crate::app_api::run_command_with_timeout(&mut cmd, SECRETS_TIMEOUT_SECS) {
        Ok((0, _)) => {
            item.detail = "Installed and signed in with a saved token.".to_string();
        }
        _ => {
            item.state = "missing";
            item.detail = "Installed, but no saved Claude token was found.".to_string();
            item.hint = Some("A human saves the token with the secrets recipe.".to_string());
        }
    }
}

fn builder_item(repo: &Path, id: &'static str, label: &'static str, binary: &str, hands_on: bool) -> Item {
    let mut item = Item::new(id, label, on_path(binary).is_some(), false);
    item.file = Some(plug_file(id));
    item.guard = Some(plug_is_on(repo, id));
    if item.state == "ok" {
        item.detail = "Installed.".to_string();
        if id == "claude" {
            claude_state(repo, hands_on, &mut item);
        } else {
            item.state = "not_checked";
            item.detail = "Installed. Sign-in is not checked here.".to_string();
        }
    } else if id == "claude" {
        item.detail = "Not found on PATH.".to_string();
        item.command = Some("npm install -g @anthropic-ai/claude-code".to_string());
    } else {
        item.detail = "Not found on PATH.".to_string();
        item.hint = Some("Install Antigravity so the agy command is on PATH.".to_string());
    }
    item
}

fn plug_item(repo: &Path, id: &'static str, label: &'static str) -> Item {
    let on = plug_is_on(repo, id);
    let mut item = Item::new(id, label, on, false);
    item.file = Some(plug_file(id));
    if on {
        item.detail = "Tripwires are plugged in.".to_string();
    } else {
        item.detail = "Tripwires are not plugged in.".to_string();
        item.hint = Some(format!(
            "Ask a human to add the hook file {} (it runs the tripwire connector).",
            plug_file(id)
        ));
    }
    item
}

fn formal_item() -> Item {
    let java = find_java();
    let jar = find_jar();
    let mut item = Item::new("formal", "Formal checks", java.is_some() && jar.is_file(), false);
    if java.is_none() {
        item.detail = "Java was not found.".to_string();
        item.command = Some("brew install openjdk@25".to_string());
    } else if !jar.is_file() {
        item.detail = "tla2tools.jar was not found.".to_string();
        item.command = Some("download tla2tools.jar to ~/.reins/tools/tla2tools.jar".to_string());
    } else {
        item.detail = "Java and tla2tools.jar found.".to_string();
    }
    item
}

fn video_item() -> Item {
    let has_ffmpeg = on_path("ffmpeg").is_some();
    let has_node = on_path("node").is_some();
    let has_playwright = node_modules().join("playwright").is_dir();
    let mut item = Item::new("video", "Video briefs", has_ffmpeg && has_node && has_playwright, false);
    if !has_ffmpeg {
        item.detail = "ffmpeg was not found.".to_string();
        item.command = Some("brew install ffmpeg".to_string());
    } else if !has_node {
        item.detail = "node was not found.".to_string();
        item.command = Some("brew install node".to_string());
    } else if !has_playwright {
        item.detail = "playwright was not found.".to_string();
        item.command = Some("npm install -g playwright".to_string());
    } else {
        item.detail = "ffmpeg, node and playwright found.".to_string();
    }
    item
}

fn plain_file_exists(path: &Path) -> bool {
    fs::symlink_metadata(path).map(|m| m.is_file()).unwrap_or(false)
}

pub fn setup_view(repo: &Path, hands_on: bool) -> Value {
    let claude = builder_item(repo, "claude", "Claude Code", "claude", hands_on);
    let agy = builder_item(repo, "agy", "Antigravity", "agy", hands_on);
    let gitleaks = Item::new("gitleaks", "gitleaks", on_path("gitleaks").is_some(), true)
        .detail(if on_path("gitleaks").is_some() { "Installed." } else { "Not found on PATH." })
        .command("brew install gitleaks");
    let sandbox = Item::new("sandbox", "Mac sandbox", on_path("sandbox-exec").is_some(), true)
        .detail(if on_path("sandbox-exec").is_some() { "sandbox-exec found." } else { "sandbox-exec not found." })
        .hint("sandbox-exec ships with macOS. Run Reins on a Mac.");
    let builder_ok = claude.state != "missing" || agy.state != "missing";
    let builder = Item::new("builder", "A builder AI", builder_ok, true)
        .detail(if builder_ok { "At least one builder is installed." } else { "Neither claude nor agy was found." })
        .hint("Install claude or agy.");

    let home = home_dir().unwrap_or_default();
    let agents = home.join("Library").join("LaunchAgents");
    let timers_on = plain_file_exists(&agents.join("com.reins.night-run.plist")) || plain_file_exists(&agents.join("com.reins.phone.plist"));
    let phone = Item::new("phone", "Phone link", plain_file_exists(&repo.join(".reins").join("phone.json")), false)
        .hint("A human sets up the phone link (.reins/phone.json).");
    let github_on = read_settings(repo)
        .and_then(|s| s.get("hands").and_then(|h| h.get("github")).and_then(|g| g.get("on")).and_then(|v| v.as_bool()))
        .unwrap_or(false);
    let github = Item::new("github", "GitHub", github_on, false).hint("A human turns it on in .reins/settings.json.");
    let timers = Item::new("timers", "Night timers", timers_on, false).hint("A human installs the launchd timers.");

    let groups: Vec<(&str, &str, Vec<Item>)> = vec![
        ("builders", "Builders", vec![claude, agy]),
        (
            "guarded_tools",
            "Other AI tools",
            vec![
                plug_item(repo, "codex", "Codex"),
                plug_item(repo, "cursor", "Cursor"),
                plug_item(repo, "copilot", "GitHub Copilot"),
                plug_item(repo, "opencode", "OpenCode"),
            ],
        ),
        ("required", "Required", vec![builder, gitleaks, sandbox]),
        ("optional", "Optional", vec![formal_item(), video_item(), phone, github, timers]),
    ];

    let required_missing: Vec<Value> = groups
        .iter()
        .filter(|(id, _, _)| *id == "required")
        .flat_map(|(_, _, items)| items.iter())
        .filter(|i| i.state == "missing")
        .map(|i| Value::Str(i.id.to_string()))
        .collect();
    let ready = required_missing.is_empty();
    let group_values: Vec<Value> = groups
        .iter()
        .map(|(id, label, items)| {
            let mut m = BTreeMap::new();
            m.insert("id".to_string(), Value::Str(id.to_string()));
            m.insert("label".to_string(), Value::Str(label.to_string()));
            m.insert("items".to_string(), Value::Array(items.iter().map(Item::to_value).collect()));
            Value::Object(m)
        })
        .collect();
    let mut root = BTreeMap::new();
    root.insert("ok".to_string(), Value::Bool(true));
    root.insert("ready".to_string(), Value::Bool(ready));
    root.insert("required_missing".to_string(), Value::Array(required_missing));
    root.insert("groups".to_string(), Value::Array(group_values));
    Value::Object(root)
}

struct ChecksGuard;

impl Drop for ChecksGuard {
    fn drop(&mut self) {
        CHECKS_ACTIVE.store(false, Ordering::SeqCst);
    }
}

/// Runs checks/run once at a time. Err is (status, message).
pub fn run_checks(repo: &Path) -> Result<Value, (u16, String)> {
    let script = repo.join("checks").join("run");
    if !plain_file_exists(&script) {
        return Err((409, "this project has no checks/run yet".to_string()));
    }
    if CHECKS_ACTIVE.swap(true, Ordering::SeqCst) {
        return Err((409, "checks are already running".to_string()));
    }
    let _guard = ChecksGuard;
    let mut cmd = Command::new(&script);
    cmd.current_dir(repo).env_remove("REINS_HANDS_ON");
    let (code, out) = crate::app_api::run_command_with_timeout(&mut cmd, CHECKS_TIMEOUT_SECS).map_err(|e| (504, e))?;
    let lines: Vec<&str> = out.lines().map(str::trim_end).filter(|l| !l.trim().is_empty()).collect();
    let failures: Vec<Value> = lines.iter().filter(|l| l.starts_with("FAIL")).map(|l| Value::Str(l.to_string())).collect();
    let mut m = BTreeMap::new();
    m.insert("ok".to_string(), Value::Bool(true));
    m.insert("passed".to_string(), Value::Bool(code == 0));
    m.insert("line".to_string(), Value::Str(lines.last().map(|l| l.to_string()).unwrap_or_default()));
    m.insert("failures".to_string(), Value::Array(failures));
    m.insert("log".to_string(), Value::Str("checks/last.log".to_string()));
    Ok(Value::Object(m))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plug_table_names_real_files_in_the_workshop() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
        for (tool, config, connector) in PLUGS {
            assert!(plug_is_on(root, tool), "{tool} plug is not on in the workshop");
            assert!(root.join(config).is_file());
            assert!(root.join(connector).is_file());
        }
        assert!(!plug_is_on(root, "nope"));
    }

    #[test]
    fn a_missing_tool_never_breaks_the_view() {
        let dir = std::env::temp_dir().join(format!("reins-setup-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let view = setup_view(&dir, false);
        assert_eq!(view.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(view.get("groups").and_then(|g| g.as_array()).map(|g| g.len()), Some(4));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn checks_need_a_script() {
        let dir = std::env::temp_dir().join(format!("reins-setup-noscript-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        assert_eq!(run_checks(&dir).unwrap_err().0, 409);
        let _ = fs::remove_dir_all(&dir);
    }
}
