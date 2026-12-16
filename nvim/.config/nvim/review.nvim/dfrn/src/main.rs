mod backend;
mod git;
mod server;

use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use clap::{Args, Parser, Subcommand};

use backend::{BackendConfig, Kind};

/// Serves differential's reading plan to review.nvim.
#[derive(Parser)]
#[command(name = "dfrn", version)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Speak the JSON-lines protocol on stdin and stdout.
    Serve {
        /// Repository to serve (defaults to the one containing the cwd).
        #[arg(long)]
        repo: Option<PathBuf>,
        #[command(flatten)]
        backend: BackendArgs,
    },
    /// One real model call: confirm the backend reads stdin, runs the fetch
    /// command, and is refused a write.
    Probe {
        #[command(flatten)]
        backend: BackendArgs,
    },
    /// Print the OpenCode agent the opencode backend runs, for
    /// ~/.config/opencode/agents/review-grouper.md.
    AgentFile,
}

#[derive(Args)]
struct BackendArgs {
    /// Which agent runs the grouping call.
    #[arg(long, value_enum, default_value = "claude-code")]
    backend: Kind,
    /// `provider/model` for the opencode backend.
    #[arg(long)]
    model: Option<String>,
    /// Seconds to wait for the grouping call.
    #[arg(long)]
    timeout_secs: Option<u64>,
}

impl BackendArgs {
    fn config(&self) -> BackendConfig {
        BackendConfig {
            kind: self.backend,
            model: self.model.clone(),
            timeout: self.timeout_secs.map(Duration::from_secs),
        }
    }
}

fn main() -> ExitCode {
    match run(Cli::parse()) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("error: {e:#}");
            ExitCode::FAILURE
        }
    }
}

fn run(cli: Cli) -> anyhow::Result<ExitCode> {
    match cli.command {
        Command::Serve { repo, backend } => {
            let dir = match repo {
                Some(r) => r,
                None => std::env::current_dir()?,
            };
            let mut server =
                server::Server::new(&dir, backend.config(), Box::new(std::io::stdout()))?;
            server.run(std::io::stdin().lock())?;
            Ok(ExitCode::SUCCESS)
        }
        Command::Probe { backend } => {
            let fetch = backend::fetch_command()?;
            let report = backend::probe(&backend.config(), &fetch)?;
            print!("{}", report.render());
            Ok(if report.passed() {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            })
        }
        Command::AgentFile => {
            print!("{}", backend::opencode_agent_file(&backend::fetch_command()?));
            Ok(ExitCode::SUCCESS)
        }
    }
}
