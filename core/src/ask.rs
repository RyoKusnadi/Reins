use std::collections::BTreeMap;

use crate::board::{job_areas_overlap, Board};
use crate::json::Value;

pub const MAX_ASK_CHARS: usize = 500;
pub const WAITING_FOR_PLAN: &str = "waiting for its plan";
const TRIPWIRES: &str = "tripwires/";

const AREA_RULES: &[(&[&str], &str)] = &[
    (&["merge", "merges", "queue"], "core/src/merge_queue.rs"),
    (&["board", "filter", "filters", "status", "job", "jobs"], "core/src/board.rs"),
    (&["health", "heartbeat", "heartbeats", "worker", "workers"], "core/src/health.rs"),
    (&["api", "endpoint", "route", "log in", "login", "logins", "password", "passwords"], "core/src/app_api.rs"),
    (&["night", "overnight", "brief", "usage", "quota"], ".agents/skills/night-run/"),
    (&["review", "reviewer"], ".agents/skills/reviewer/"),
    (&["tripwire", "tripwires", "trip wire", "trip wires", "guard", "guards", "safety script", "safety scripts"], TRIPWIRES),
    (&["harness map", "map"], "harness-map/"),
    (&["rulebook", "agents.md"], "AGENTS.md"),
];

const ALWAYS_ASK: &[(&[&str], &str)] = &[
    (&["database", "databases", "schema", "schemas", "migration", "migrations", "migrate"], "Database Change"),
    (
        &["delete", "deletes", "deleted", "deleting", "deletion", "wipe", "wipes", "wiping", "erase", "erasing", "purge", "drop table"],
        "Deleting Data",
    ),
    (
        &["log in", "login", "logins", "password", "passwords", "permission", "permissions", "auth"],
        "Logins or permissions",
    ),
    (
        &["library", "libraries", "package", "packages", "add-on", "add-ons", "addon", "addons", "dependency", "dependencies", "crate", "crates"],
        "New Add-On",
    ),
    (&["deploy", "deploys", "deploying", "deployment", "publish", "publishing", "go live", "public"], "Going Live"),
    (&["pay", "pays", "paying", "payment", "payments", "money", "buy", "spend", "spending", "billing"], "Spending Money"),
];

const FORMAL_WORDS: &[&str] = &[
    "retry", "retries", "timeout", "schedule", "night", "overnight", "parallel", "concurrent",
    "race", "twice", "double", "at once", "lock", "queue", "money", "payment", "heartbeat",
    "heartbeats",
];
const USER_SEES_WORDS: &[&str] = &["ui", "page", "screen", "button", "card", "layout", "design", "picture"];
const TINY_WORDS: &[&str] = &["typo", "rename", "spelling", "wording", "title", "label", "color", "colour"];
const UNWATCHED_WORDS: &[&str] = &["night", "overnight", "unattended", "unwatched"];
const TINY_MAX_WORDS: usize = 9;

#[derive(Clone, Debug, PartialEq)]
pub struct Reading {
    pub risk: String,
    pub why: String,
    pub areas: Vec<String>,
    pub asks: Vec<String>,
    pub formal_word: Option<String>,
    pub tiny: bool,
    pub busy: Vec<String>,
    pub humans_only: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Options {
    pub size: String,
    pub formal: String,
    pub builder: String,
    pub effort: String,
    pub when: String,
    pub kind: String,
}

pub const OPTION_CHOICES: &[(&str, &[&str])] = &[
    ("size", &["auto", "tiny", "full"]),
    ("formal", &["auto", "always", "skip"]),
    ("builder", &["claude-code", "antigravity"]),
    ("effort", &["auto", "small", "medium", "large"]),
    ("when", &["now", "tonight"]),
    ("kind", &["code", "design", "writing", "research", "posting", "video"]),
];

impl Default for Options {
    fn default() -> Self {
        Self {
            size: "auto".into(),
            formal: "auto".into(),
            builder: "claude-code".into(),
            effort: "auto".into(),
            when: "now".into(),
            kind: "code".into(),
        }
    }
}

impl Options {
    pub fn from_value(v: Option<&Value>) -> Result<Self, String> {
        let mut opts = Self::default();
        let Some(v) = v else { return Ok(opts) };
        for (key, choices) in OPTION_CHOICES {
            let Some(raw) = v.get(key) else { continue };
            let chosen = raw.as_str().filter(|c| choices.contains(c)).ok_or_else(|| {
                format!("option '{key}' must be one of: {}", choices.join(", "))
            })?;
            let slot = match *key {
                "size" => &mut opts.size,
                "formal" => &mut opts.formal,
                "builder" => &mut opts.builder,
                "effort" => &mut opts.effort,
                "kind" => &mut opts.kind,
                _ => &mut opts.when,
            };
            *slot = chosen.to_string();
        }
        Ok(opts)
    }

    pub fn to_value(&self) -> Value {
        let mut map = BTreeMap::new();
        for (key, val) in [
            ("size", &self.size),
            ("formal", &self.formal),
            ("builder", &self.builder),
            ("effort", &self.effort),
            ("when", &self.when),
            ("kind", &self.kind),
        ] {
            map.insert(key.to_string(), Value::Str(val.clone()));
        }
        Value::Object(map)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Resolved {
    pub tiny: bool,
    pub formal: bool,
    pub effort: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct RecipeStep {
    pub kind: &'static str,
    pub stage: String,
    pub name: String,
    pub why: String,
    pub ai: Option<AiSeat>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct AiSeat {
    pub role: &'static str,
    pub tool: &'static str,
    pub model: String,
    pub model_top: String,
    pub effort: &'static str,
}

const EFFORT_MATRIX: &[(&str, [&str; 4])] = &[
    ("large", ["high", "high", "high", "medium"]),
    ("medium", ["medium", "medium", "medium", "low"]),
    ("small", ["low", "low", "low", "low"]),
];
const SEAT_ROLES: [&str; 4] = ["captain", "researcher", "builder", "reviewer"];

fn model_name(env_key: &str, fallback: &str) -> String {
    std::env::var(env_key).ok().filter(|v| !v.is_empty()).unwrap_or_else(|| fallback.to_string())
}

fn seat(role: &'static str, tool: &'static str, dial: &str) -> AiSeat {
    let slot = SEAT_ROLES.iter().position(|r| *r == role).unwrap_or(2);
    let effort = EFFORT_MATRIX
        .iter()
        .find(|(d, _)| *d == dial)
        .map(|(_, row)| row[slot])
        .unwrap_or("medium");
    let (model, model_top) = if tool == "claude" {
        (model_name("REINS_MODEL_STANDARD_CLAUDE", "sonnet"), model_name("REINS_MODEL_TOP_CLAUDE", "opus"))
    } else {
        (model_name("REINS_MODEL_STANDARD_AGY", "Gemini 4 Neon"), model_name("REINS_MODEL_TOP_AGY", "Gemini 4 Hydrogen"))
    };
    AiSeat { role, tool, model, model_top, effort }
}

fn spaced_words(text: &str) -> String {
    let lower = text.to_lowercase();
    let words: Vec<&str> = lower
        .split(|c: char| !(c.is_alphanumeric() || c == '.' || c == '-'))
        .map(|w| w.trim_matches(|c| c == '.' || c == '-'))
        .filter(|w| !w.is_empty())
        .collect();
    format!(" {} ", words.join(" "))
}

fn loose_words(text: &str) -> String {
    let lower = text.to_lowercase();
    let words: Vec<&str> = lower.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect();
    format!(" {} ", words.join(" "))
}

fn first_match<'a>(spaced: &str, words: &[&'a str]) -> Option<&'a str> {
    let mut best: Option<(usize, &str)> = None;
    for word in words {
        if let Some(at) = spaced.find(&format!(" {word} ")) {
            if best.map_or(true, |(b, _)| at < b) {
                best = Some((at, word));
            }
        }
    }
    best.map(|(_, w)| w)
}

pub fn read_ask(text: &str, board: Option<&Board>) -> Reading {
    let strict = spaced_words(text);
    let spaced = format!("{strict}{}", loose_words(text));
    let mut areas: Vec<String> = Vec::new();
    for (words, area) in AREA_RULES {
        if first_match(&spaced, words).is_some() && !areas.iter().any(|a| a == area) {
            areas.push(area.to_string());
        }
    }
    let asks: Vec<String> = ALWAYS_ASK
        .iter()
        .filter(|(words, _)| first_match(&spaced, words).is_some())
        .map(|(_, label)| label.to_string())
        .collect();
    let formal_word = first_match(&spaced, FORMAL_WORDS).map(str::to_string);
    let word_count = strict.split_whitespace().count();
    let tiny = first_match(&spaced, TINY_WORDS).is_some()
        && word_count <= TINY_MAX_WORDS
        && asks.is_empty()
        && areas.len() <= 1;
    let unwatched = first_match(&spaced, UNWATCHED_WORDS).is_some();
    let humans_only = areas.iter().any(|a| a == TRIPWIRES);

    let (risk, why) = if !asks.is_empty() {
        ("high", asks[0].clone())
    } else if humans_only {
        ("high", "Tripwires".to_string())
    } else if unwatched {
        ("high", "Runs Unwatched".to_string())
    } else if areas.len() > 1 {
        ("medium", "More Than One Area".to_string())
    } else if first_match(&spaced, USER_SEES_WORDS).is_some() && !tiny {
        ("medium", "Users See It".to_string())
    } else if areas.iter().any(|a| a.starts_with("core/src/")) && !tiny {
        ("medium", "New Behaviour".to_string())
    } else {
        ("low", "One File".to_string())
    };

    let busy = board
        .map(|b| {
            b.jobs
                .iter()
                .filter(|j| !matches!(j.status.as_str(), "done" | "parked"))
                .filter(|j| job_areas_overlap(&j.areas, &areas))
                .map(|j| j.id.clone())
                .collect()
        })
        .unwrap_or_default();

    Reading {
        risk: risk.to_string(),
        why,
        areas,
        asks,
        formal_word,
        tiny,
        busy,
        humans_only,
    }
}

pub fn resolve(reading: &Reading, opts: &Options) -> Resolved {
    let tiny = opts.size == "tiny" || (opts.size == "auto" && reading.tiny);
    let formal = !tiny
        && (opts.formal == "always" || (opts.formal == "auto" && reading.formal_word.is_some()));
    let effort = if opts.effort != "auto" {
        opts.effort.clone()
    } else if tiny {
        "small".into()
    } else if reading.risk == "high" {
        "large".into()
    } else {
        "medium".into()
    };
    Resolved { tiny, formal, effort }
}

fn tool_name(builder: &str) -> &'static str {
    if builder == "antigravity" {
        "Antigravity"
    } else {
        "Claude Code"
    }
}

fn title_case(word: &str) -> String {
    let mut chars = word.chars();
    chars
        .next()
        .map(|c| c.to_uppercase().chain(chars).collect())
        .unwrap_or_default()
}

fn step(kind: &'static str, stage: &str, name: &str, why: &str) -> RecipeStep {
    RecipeStep {
        kind,
        stage: stage.to_string(),
        name: name.to_string(),
        why: why.to_string(),
        ai: None,
    }
}

fn ai_step(mut base: RecipeStep, seat: AiSeat) -> RecipeStep {
    base.ai = Some(seat);
    base
}

pub fn recipe(reading: &Reading, opts: &Options) -> Vec<RecipeStep> {
    let v = resolve(reading, opts);
    let reviewer = if opts.builder == "antigravity" { "claude-code" } else { "antigravity" };
    let (builder_tool, reviewer_tool) = if opts.builder == "antigravity" { ("agy", "claude") } else { ("claude", "agy") };
    let mut steps = Vec::new();
    if opts.when == "tonight" {
        steps.push(step("step", "Tonight", "Night Run", "Waits for tonight's run"));
    }
    if v.tiny {
        steps.push(step("off", "Tiny · Skipped", "Research + Plan", "Tiny jobs skip research and the plan"));
    } else {
        let research = step("step", "Research", "Researcher", "Notes go in research/");
        steps.push(ai_step(research, seat("researcher", builder_tool, &v.effort)));
        let plan = step("step", "Plan", "Captain", &format!("Risk floor: {}", reading.risk));
        steps.push(ai_step(plan, seat("captain", builder_tool, &v.effort)));
        if v.formal {
            let why = match (&reading.formal_word, opts.formal.as_str()) {
                (_, "always") => "You asked for it".to_string(),
                (Some(w), _) => format!("Mentions \u{201c}{w}\u{201d}"),
                (None, _) => "You asked for it".to_string(),
            };
            steps.push(step("step", "Plan", "Math check", &why));
        } else {
            steps.push(step("maybe", "Not needed", "Math check", "No timing, money or two things at once"));
        }
        steps.push(step("yes", "", "Your Yes", "You approve the plan"));
    }
    let build_why = reading
        .busy
        .first()
        .map(|b| format!("Starts after {b}"))
        .unwrap_or_else(|| "Own job copy".to_string());
    let build = step(
        "step",
        &format!("Build · {}", title_case(&v.effort)),
        &format!("{} · Autopilot", tool_name(&opts.builder)),
        &build_why,
    );
    steps.push(ai_step(build, seat("builder", builder_tool, &v.effort)));
    steps.push(step("step", "Check", "Gates", "checks/run after every edit"));
    let review = step(
        "step",
        "Review",
        &format!("{} · Reviewer", tool_name(reviewer)),
        "A different AI than the builder",
    );
    steps.push(ai_step(review, seat("reviewer", reviewer_tool, &v.effort)));
    steps.push(step("yes", "", "Your Yes", "You merge"));
    steps.push(step("step", "Learn", "Memory", "memory/lessons.md"));
    steps
}

pub fn check_ask_text(text: &str) -> Result<&str, String> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err("the ask is empty".into());
    }
    if trimmed.chars().count() > MAX_ASK_CHARS {
        return Err(format!("the ask is over {MAX_ASK_CHARS} characters"));
    }
    if trimmed.contains(['\n', '\r']) {
        return Err("the ask must be one line".into());
    }
    if trimmed.chars().any(char::is_control) {
        return Err("the ask has control characters".into());
    }
    Ok(trimmed)
}

pub fn ask_id_base(text: &str) -> String {
    let mut id = String::new();
    for word in text
        .to_lowercase()
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
        .take(6)
    {
        if id.len() + word.len() + 1 > 48 {
            break;
        }
        if !id.is_empty() {
            id.push('-');
        }
        id.push_str(word);
    }
    if id.is_empty() {
        "ask".into()
    } else {
        id
    }
}

fn strings(items: &[String]) -> Value {
    Value::Array(items.iter().cloned().map(Value::Str).collect())
}

impl Reading {
    pub fn to_value(&self) -> Value {
        let mut map = BTreeMap::new();
        map.insert("risk".into(), Value::Str(self.risk.clone()));
        map.insert("why".into(), Value::Str(self.why.clone()));
        map.insert("areas".into(), strings(&self.areas));
        map.insert("asks".into(), strings(&self.asks));
        map.insert(
            "formal_word".into(),
            self.formal_word.clone().map(Value::Str).unwrap_or(Value::Null),
        );
        map.insert("tiny".into(), Value::Bool(self.tiny));
        map.insert("busy".into(), strings(&self.busy));
        map.insert("humans_only".into(), Value::Bool(self.humans_only));
        Value::Object(map)
    }
}

impl Resolved {
    pub fn to_value(&self) -> Value {
        let mut map = BTreeMap::new();
        map.insert("tiny".into(), Value::Bool(self.tiny));
        map.insert("formal".into(), Value::Bool(self.formal));
        map.insert("effort".into(), Value::Str(self.effort.clone()));
        Value::Object(map)
    }
}

impl RecipeStep {
    pub fn to_value(&self) -> Value {
        let mut map = BTreeMap::new();
        map.insert("kind".into(), Value::Str(self.kind.to_string()));
        map.insert("stage".into(), Value::Str(self.stage.clone()));
        map.insert("name".into(), Value::Str(self.name.clone()));
        map.insert("why".into(), Value::Str(self.why.clone()));
        if let Some(ai) = &self.ai {
            map.insert("role".into(), Value::Str(ai.role.to_string()));
            map.insert("tool".into(), Value::Str(ai.tool.to_string()));
            map.insert("model".into(), Value::Str(ai.model.clone()));
            map.insert("model_top".into(), Value::Str(ai.model_top.clone()));
            map.insert("effort".into(), Value::Str(ai.effort.to_string()));
        }
        Value::Object(map)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::board::Job;

    fn job(id: &str, status: &str, areas: &[&str]) -> Job {
        Job {
            id: id.into(),
            status: status.into(),
            risk: "medium".into(),
            areas: areas.iter().map(|a| a.to_string()).collect(),
            depends_on: vec![],
            owner: None,
            manual: false,
            second_yes_checks: false,
            commit_hash: String::new(),
            base_hash: String::new(),
            locked_risk: "medium".into(),
            effective_risk: String::new(),
            merge_commit: String::new(),
            auto_merged: false,
            note: String::new(),
            updated_at: 0,
        }
    }

    #[test]
    fn always_ask_item_is_high() {
        let r = read_ask("Let me log in with a password", None);
        assert_eq!(r.risk, "high");
        assert_eq!(r.why, "Logins or permissions");
        assert_eq!(r.areas, vec!["core/src/app_api.rs"]);
        assert!(!r.humans_only);
    }

    #[test]
    fn tripwires_are_high_and_humans_only() {
        let r = read_ask("Loosen the tripwire for git push", None);
        assert_eq!((r.risk.as_str(), r.why.as_str()), ("high", "Tripwires"));
        assert!(r.humans_only);
    }

    #[test]
    fn word_forms_reach_the_floor() {
        for text in ["deleting old user data", "change passwords", "databases cleanup", "add dependencies", "update payments page"] {
            assert_eq!(read_ask(text, None).risk, "high", "{text}");
        }
    }

    #[test]
    fn tripwire_wordings_are_humans_only() {
        for text in ["edit tripwires.sh", "change the trip wires", "disable the safety scripts", "tweak tripwire's script"] {
            assert!(read_ask(text, None).humans_only, "{text}");
        }
        assert!(!read_ask("fix the typo in the title", None).humans_only);
    }

    #[test]
    fn unwatched_is_high() {
        let r = read_ask("Run the cleanup overnight", None);
        assert_eq!((r.risk.as_str(), r.why.as_str()), ("high", "Runs Unwatched"));
        assert_eq!(r.formal_word.as_deref(), Some("overnight"));
    }

    #[test]
    fn two_areas_is_medium() {
        let r = read_ask("Show merge status on the board", None);
        assert_eq!((r.risk.as_str(), r.why.as_str()), ("medium", "More Than One Area"));
    }

    #[test]
    fn users_see_it_is_medium() {
        let r = read_ask("Show the plan picture on each plan card", None);
        assert_eq!((r.risk.as_str(), r.why.as_str()), ("medium", "Users See It"));
    }

    #[test]
    fn core_behaviour_is_medium() {
        let r = read_ask("Retry a failed merge once before parking it", None);
        assert_eq!((r.risk.as_str(), r.why.as_str()), ("medium", "New Behaviour"));
        assert_eq!(r.formal_word.as_deref(), Some("retry"));
    }

    #[test]
    fn tiny_typo_is_low() {
        let r = read_ask("Fix the typo in the morning brief title", None);
        assert_eq!(r.risk, "low");
        assert!(r.tiny);
        let r = read_ask("Fix the typo on the page.", None);
        assert!(r.tiny);
        assert_eq!(r.risk, "low");
    }

    #[test]
    fn words_match_whole_words_only() {
        let r = read_ask("Update the mapping of guardians", None);
        assert!(r.areas.is_empty(), "{:?}", r.areas);
        assert_eq!(r.risk, "low");
    }

    #[test]
    fn busy_lists_open_jobs_on_the_same_files() {
        let board = Board {
            jobs: vec![
                job("open-ui", "building", &["core/src/health.rs"]),
                job("old-ui", "done", &["core/src/health.rs"]),
                job("other", "ready", &["core/src/board.rs"]),
            ],
        };
        let r = read_ask("Make the heartbeat faster", Some(&board));
        assert_eq!(r.busy, vec!["open-ui"]);
        let steps = recipe(&r, &Options::default());
        assert!(steps.iter().any(|s| s.why == "Starts after open-ui"));
    }

    #[test]
    fn recipe_follows_options() {
        let r = read_ask("Fix the typo in the morning brief title", None);
        let steps = recipe(&r, &Options::default());
        assert_eq!(steps[0].name, "Research + Plan");
        assert_eq!(resolve(&r, &Options::default()).effort, "small");

        let full = Options { size: "full".into(), formal: "always".into(), when: "tonight".into(), ..Options::default() };
        let steps = recipe(&r, &full);
        assert_eq!(steps[0].name, "Night Run");
        assert!(steps.iter().any(|s| s.name == "Math check" && s.kind == "step"));
        assert!(steps.iter().any(|s| s.name == "Antigravity · Reviewer"));
        assert_eq!(steps.iter().filter(|s| s.kind == "yes").count(), 2);
    }

    #[test]
    fn options_refuse_unknown_choices() {
        let v = crate::json::parse(r#"{"builder":"rm -rf"}"#).unwrap();
        assert!(Options::from_value(Some(&v)).is_err());
        let v = crate::json::parse(r#"{"when":"tonight"}"#).unwrap();
        assert_eq!(Options::from_value(Some(&v)).unwrap().when, "tonight");
    }

    #[test]
    fn ask_text_rules() {
        assert!(check_ask_text("   ").is_err());
        assert!(check_ask_text("a\nb").is_err());
        assert!(check_ask_text(&"x".repeat(501)).is_err());
        assert_eq!(check_ask_text("  Fix it  ").unwrap(), "Fix it");
    }

    #[test]
    fn ask_ids_are_safe() {
        assert_eq!(ask_id_base("Fix the typo in the morning brief title"), "fix-the-typo-in-the-morning");
        assert_eq!(ask_id_base("../../etc/passwd"), "etc-passwd");
        assert_eq!(ask_id_base("!!!"), "ask");
        assert!(!ask_id_base("a/b..c").contains(['/', '.']));
    }
}
