use std::path::PathBuf;
use std::process;

use reins_board::board::{
    add_job, claim_job, init_board, load_board, load_speeds, promote_jobs, resolve_main_repo,
    now_epoch, transition_job, wake_paused,
};
use reins_board::app_api::record_ask;
use reins_board::ask::Options;
use reins_board::health::run_health;
use reins_board::json::Value;
use reins_board::merge_queue::{enqueue_job, record_merge, run_merge_queue, undo_merge};
use reins_board::runner::{dispatch, race};

fn take_opt(args: &[String], i: &mut usize, flag: &str) -> Result<String, String> {
    if *i + 1 >= args.len() {
        return Err(format!("missing value for {flag}"));
    }
    *i += 1;
    Ok(args[*i].clone())
}

fn run_cli() -> Result<String, String> {
    let raw: Vec<String> = std::env::args().skip(1).collect();
    let mut repo_arg: Option<PathBuf> = None;
    let mut rest: Vec<String> = Vec::new();
    let mut i = 0;
    while i < raw.len() {
        if raw[i] == "--repo" {
            repo_arg = Some(PathBuf::from(take_opt(&raw, &mut i, "--repo")?));
        } else {
            rest.push(raw[i].clone());
        }
        i += 1;
    }
    if rest.is_empty() {
        return Err("usage: reins-board [--repo DIR] <init|add|ask|promote|claim|transition|list|status|show|health|watch|enqueue|merge-queue|record-merge|undo|dispatch|wake|race> ...".to_string());
    }
    let repo = resolve_main_repo(repo_arg)?;
    reins_board::captain::set_trusted(&repo);
    let cmd = rest[0].as_str();
    let sub = &rest[1..];

    match cmd {
        "init" => {
            init_board(&repo)?;
            Ok("{\"ok\": true}\n".to_string())
        }
        "add" => {
            if sub.is_empty() {
                return Err("usage: add <job> [--risk ...] [--areas ...] [--depends-on ...] [--manual] [--second-yes]".to_string());
            }
            let id = &sub[0];
            let mut risk: Option<String> = None;
            let mut areas: Vec<String> = Vec::new();
            let mut deps: Vec<String> = Vec::new();
            let mut manual = false;
            let mut second_yes = false;
            let mut k = 1;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--risk" => risk = Some(take_opt(sub, &mut k, "--risk")?),
                    "--areas" => {
                        let v = take_opt(sub, &mut k, "--areas")?;
                        areas.extend(v.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()));
                    }
                    "--depends-on" => {
                        let v = take_opt(sub, &mut k, "--depends-on")?;
                        deps.extend(v.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()));
                    }
                    "--manual" => manual = true,
                    "--second-yes" => second_yes = true,
                    other => return Err(format!("unknown add flag: {other}")),
                }
                k += 1;
            }
            let job = add_job(&repo, id, risk.as_deref(), areas, deps, manual, second_yes)?;
            Ok(job.to_value().to_pretty_string())
        }
        "ask" => {
            let mut text: Option<String> = None;
            let mut source = "app".to_string();
            let mut k = 0;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--text" => text = Some(take_opt(sub, &mut k, "--text")?),
                    "--source" => source = take_opt(sub, &mut k, "--source")?,
                    other => return Err(format!("unknown ask flag: {other}")),
                }
                k += 1;
            }
            let text = text.ok_or("usage: ask --text <one sentence> [--source app|phone|bug|upkeep]")?;
            let recorded = record_ask(&repo, &text, &Options::default(), &source).map_err(|(_, msg)| msg)?;
            let mut root = std::collections::BTreeMap::new();
            root.insert("ok".to_string(), Value::Bool(true));
            root.insert("id".to_string(), Value::Str(recorded.id));
            root.insert("job".to_string(), recorded.job.to_value());
            Ok(Value::Object(root).to_pretty_string())
        }
        "promote" => {
            let promoted = promote_jobs(&repo)?;
            Ok(Value::Array(promoted.into_iter().map(Value::Str).collect()).to_pretty_string())
        }
        "claim" => {
            if sub.is_empty() {
                return Err("usage: claim <owner> [--job <id>]".to_string());
            }
            let owner = &sub[0];
            let mut specific: Option<String> = None;
            let mut k = 1;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--job" => specific = Some(take_opt(sub, &mut k, "--job")?),
                    other => return Err(format!("unknown claim flag: {other}")),
                }
                k += 1;
            }
            Ok(claim_job(&repo, owner, specific.as_deref())?.to_pretty_string())
        }
        "transition" => {
            if sub.len() < 2 {
                return Err("usage: transition <job> <status> [--commit <sha>] [--note <text>]".to_string());
            }
            let id = &sub[0];
            let status = &sub[1];
            let mut commit: Option<String> = None;
            let mut note: Option<String> = None;
            let mut k = 2;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--commit" => commit = Some(take_opt(sub, &mut k, "--commit")?),
                    "--note" => note = Some(take_opt(sub, &mut k, "--note")?),
                    other => return Err(format!("unknown transition flag: {other}")),
                }
                k += 1;
            }
            Ok(transition_job(&repo, id, status, commit.as_deref(), note.as_deref())?
                .to_value()
                .to_pretty_string())
        }
        "list" | "status" | "show" => {
            let board = load_board(&repo)?;
            if let Some(id) = sub.first() {
                let job = board
                    .find(id)
                    .ok_or_else(|| format!("job '{id}' not found"))?;
                Ok(job.to_value().to_pretty_string())
            } else if cmd == "status" || cmd == "show" {
                let speeds = load_speeds(&repo)?;
                let mut m = std::collections::BTreeMap::new();
                m.insert("board".to_string(), board.to_value());
                m.insert("speeds".to_string(), speeds.to_value());
                Ok(Value::Object(m).to_pretty_string())
            } else {
                Ok(board.to_value().to_pretty_string())
            }
        }
        "health" | "watch" => {
            let mut stale = 120u64;
            let mut k = 0;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--stale-seconds" => {
                        let s = take_opt(sub, &mut k, "--stale-seconds")?;
                        stale = s.parse().map_err(|_| format!("bad stale seconds: {s}"))?;
                    }
                    other => return Err(format!("unknown health flag: {other}")),
                }
                k += 1;
            }
            Ok(run_health(&repo, stale)?.to_pretty_string())
        }
        "enqueue" => {
            if sub.is_empty() {
                return Err("usage: enqueue <job> --commit <sha> [--base <sha>] [--manual] [--second-yes]".to_string());
            }
            let id = &sub[0];
            let mut commit: Option<String> = None;
            let mut base: Option<String> = None;
            let mut manual = false;
            let mut second_yes = false;
            let mut k = 1;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--commit" => commit = Some(take_opt(sub, &mut k, "--commit")?),
                    "--base" => base = Some(take_opt(sub, &mut k, "--base")?),
                    "--manual" => manual = true,
                    "--second-yes" => second_yes = true,
                    other => return Err(format!("unknown enqueue flag: {other}")),
                }
                k += 1;
            }
            let c = commit.ok_or("enqueue requires --commit <sha>")?;
            Ok(enqueue_job(&repo, id, &c, base.as_deref(), manual, second_yes)?
                .to_value()
                .to_pretty_string())
        }
        "merge-queue" => {
            if sub.first().map(String::as_str) != Some("run") {
                return Err("usage: merge-queue run [--target-branch main]".to_string());
            }
            let mut target = "main".to_string();
            let mut k = 1;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--target-branch" => target = take_opt(sub, &mut k, "--target-branch")?,
                    other => return Err(format!("unknown merge-queue flag: {other}")),
                }
                k += 1;
            }
            Ok(run_merge_queue(&repo, &target)?.to_pretty_string())
        }
        "record-merge" => {
            if sub.is_empty() {
                return Err("usage: record-merge <job> --merge-commit <sha> [--target-branch main]".to_string());
            }
            let id = &sub[0];
            let mut mcommit: Option<String> = None;
            let mut target = "main".to_string();
            let mut k = 1;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--merge-commit" => mcommit = Some(take_opt(sub, &mut k, "--merge-commit")?),
                    "--target-branch" => target = take_opt(sub, &mut k, "--target-branch")?,
                    other => return Err(format!("unknown record-merge flag: {other}")),
                }
                k += 1;
            }
            let mc = mcommit.ok_or("record-merge requires --merge-commit <sha>")?;
            Ok(record_merge(&repo, id, &mc, &target)?.to_pretty_string())
        }
        "undo" => {
            if sub.is_empty() {
                return Err("usage: undo <job> [--target-branch main]".to_string());
            }
            let id = &sub[0];
            let mut target = "main".to_string();
            let mut k = 1;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--target-branch" => target = take_opt(sub, &mut k, "--target-branch")?,
                    other => return Err(format!("unknown undo flag: {other}")),
                }
                k += 1;
            }
            Ok(undo_merge(&repo, id, &target)?.to_pretty_string())
        }
        "dispatch" => {
            let mut workers = 2usize;
            let mut tool: Option<String> = None;
            let mut k = 0;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--max-workers" => {
                        let w = take_opt(sub, &mut k, "--max-workers")?;
                        workers = w.parse().map_err(|_| format!("bad --max-workers: {w}"))?;
                    }
                    "--tool" => tool = Some(take_opt(sub, &mut k, "--tool")?),
                    other => return Err(format!("unknown dispatch flag: {other}")),
                }
                k += 1;
            }
            Ok(dispatch(&repo, workers, tool.as_deref())?.to_pretty_string())
        }
        "wake" => {
            let woke = wake_paused(&repo, now_epoch())?;
            let mut out = std::collections::BTreeMap::new();
            out.insert("woke".to_string(), Value::Array(woke.into_iter().map(Value::Str).collect()));
            Ok(Value::Object(out).to_pretty_string())
        }
        "race" => {
            if sub.is_empty() {
                return Err("usage: race <job> [--tries 3] [--tool claude|agy]".to_string());
            }
            let id = &sub[0];
            let mut tries = 3usize;
            let mut tool: Option<String> = None;
            let mut k = 1;
            while k < sub.len() {
                match sub[k].as_str() {
                    "--tries" => {
                        let t = take_opt(sub, &mut k, "--tries")?;
                        tries = t.parse().map_err(|_| format!("bad --tries: {t}"))?;
                    }
                    "--tool" => tool = Some(take_opt(sub, &mut k, "--tool")?),
                    other => return Err(format!("unknown race flag: {other}")),
                }
                k += 1;
            }
            Ok(race(&repo, id, tries, tool.as_deref())?.to_pretty_string())
        }
        other => Err(format!("unknown command: {other}")),
    }
}

fn main() {
    match run_cli() {
        Ok(out) => print!("{out}"),
        Err(err) => {
            eprintln!("reins-board error: {err}");
            process::exit(1);
        }
    }
}
