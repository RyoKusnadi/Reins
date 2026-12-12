use std::path::PathBuf;
use std::process;

use reins_board::app_api::{generate_nonce, run_server, AppConfig};
use reins_board::board::resolve_main_repo;

fn take_opt(args: &[String], i: &mut usize, flag: &str) -> Result<String, String> {
    if *i + 1 >= args.len() {
        return Err(format!("missing value for {flag}"));
    }
    *i += 1;
    Ok(args[*i].clone())
}

fn parse_and_run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut repo_arg: Option<PathBuf> = None;
    let mut host = "127.0.0.1".to_string();
    let mut port: u16 = 7420;
    let mut port_file: Option<PathBuf> = None;
    let mut nonce: Option<String> = None;
    let mut quota_file: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--help" | "-h" => {
                println!(
                    "usage: reins-app [--repo DIR] [--host 127.0.0.1] [--port N] [--port-file FILE] [--nonce-file FILE] [--quota-file FILE] [--projects]"
                );
                return Ok(());
            }
            "--repo" => repo_arg = Some(PathBuf::from(take_opt(&args, &mut i, "--repo")?)),
            "--host" => host = take_opt(&args, &mut i, "--host")?,
            "--port" => {
                let raw = take_opt(&args, &mut i, "--port")?;
                port = raw
                    .parse::<u16>()
                    .map_err(|e| format!("invalid --port '{raw}': {e}"))?;
            }
            "--port-file" => {
                port_file = Some(PathBuf::from(take_opt(&args, &mut i, "--port-file")?))
            }
            "--nonce" => nonce = Some(take_opt(&args, &mut i, "--nonce")?),
            "--nonce-file" => {
                let path = take_opt(&args, &mut i, "--nonce-file")?;
                let text = std::fs::read_to_string(&path).map_err(|e| format!("cannot read --nonce-file {path}: {e}"))?;
                nonce = Some(text.trim().to_string());
            }
            "--quota-file" => {
                quota_file = Some(PathBuf::from(take_opt(&args, &mut i, "--quota-file")?))
            }
            "--projects" => {}
            other => return Err(format!("unknown option '{other}'")),
        }
        i += 1;
    }

    let repo = resolve_main_repo(repo_arg)?;
    let final_nonce = match nonce {
        Some(n) if !n.trim().is_empty() => n,
        Some(_) => return Err("--nonce must not be empty".to_string()),
        None => generate_nonce()?,
    };
    run_server(AppConfig {
        repo,
        host,
        port,
        port_file,
        nonce: final_nonce,
        quota_file,
        projects_home: reins_board::projects::default_home(),
    })
}

fn main() {
    if let Err(err) = parse_and_run() {
        eprintln!("reins-app: {err}");
        process::exit(1);
    }
}
