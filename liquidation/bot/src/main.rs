//! The `bex-liquidation` command line: `run`, `simulate` and `status`.
use anyhow::Result;
use bex_liquidation::{config, head, request, run, sender, simulate, status, watchset};
use clap::{Parser, Subcommand};
use std::{
    path::{Path, PathBuf},
    process::ExitCode,
};
use url::Url;

#[derive(Parser)]
#[command(name = "bex-liquidation", about = "BEX liquidation bot")]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Send one BEX request per shard of the watch set per block.
    Run {
        #[arg(long, default_value = "bot.toml")]
        config: PathBuf,
        #[arg(long, default_value = "watchset.toml")]
        watchset: PathBuf,
    },
    /// Dry-run every shard once with `bex_simulate`.
    Simulate {
        #[arg(long, default_value = "bot.toml")]
        config: PathBuf,
        #[arg(long, default_value = "watchset.toml")]
        watchset: PathBuf,
        /// Defaults to the first endpoint in the config.
        #[arg(long)]
        endpoint: Option<Url>,
        /// Evaluate without a deploy: `stateOverrides` installs solver and executor code.
        #[arg(long)]
        override_code: bool,
    },
    /// Show landings (BatchLiquidated events with your tag) in recent blocks.
    Status {
        #[arg(long, default_value = "bot.toml")]
        config: PathBuf,
        /// Window in blocks.
        #[arg(long, default_value_t = 7200)]
        blocks: u64,
    },
}

#[tokio::main]
async fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "info".into()),
        )
        .with_writer(std::io::stderr)
        .init();
    match real_main(Cli::parse()).await {
        Ok(code) => code,
        Err(e) => {
            tracing::error!("{e:#}");
            ExitCode::from(2)
        }
    }
}

async fn real_main(cli: Cli) -> Result<ExitCode> {
    match cli.cmd {
        Cmd::Run {
            config,
            watchset: ws,
        } => cmd_run(&config, &ws).await,
        Cmd::Simulate {
            config,
            watchset: ws,
            endpoint,
            override_code,
        } => cmd_simulate(&config, &ws, endpoint, override_code).await,
        Cmd::Status { config, blocks } => cmd_status(&config, blocks).await,
    }
}

async fn cmd_run(config: &Path, ws_path: &Path) -> Result<ExitCode> {
    let cfg = config::load_bot(config)?;
    let ws = watchset::load_watchset(ws_path)?;
    let signer = std::sync::Arc::new(sender::signer_from_env(&cfg)?);
    let heads = head::monotonic(head::heads(&cfg));
    run::run(&cfg, &ws, &signer, heads).await?;
    Ok(ExitCode::SUCCESS)
}

async fn cmd_simulate(
    config: &Path,
    ws_path: &Path,
    endpoint: Option<Url>,
    override_code: bool,
) -> Result<ExitCode> {
    let cfg = config::load_bot(config)?;
    let ws = watchset::load_watchset(ws_path)?;
    let signer = sender::signer_from_env(&cfg)?;
    let endpoint = endpoint.unwrap_or_else(|| cfg.endpoints[0].clone());
    let client = reqwest::Client::new();
    let head_hex = sender::rpc(
        &client,
        &cfg.rpc_http,
        "eth_blockNumber",
        serde_json::json!([]),
    )
    .await?;
    let number = u64::from_str_radix(
        head_hex.as_str().unwrap_or("0x0").trim_start_matches("0x"),
        16,
    )?;
    // simulate needs only the number; the fee fields matter to the send loop, not the dry run
    let head = head::Head {
        number,
        base_fee: 0,
        gas_used: 0,
        gas_limit: 0,
        timestamp: 0,
    };
    simulate::simulate(&cfg, &ws, &endpoint, &signer, &head, override_code).await?;
    Ok(ExitCode::SUCCESS)
}

async fn cmd_status(config: &Path, blocks: u64) -> Result<ExitCode> {
    let cfg = config::load_bot(config)?;
    let signer = sender::signer_from_env(&cfg)?;
    status::status(&cfg, request::tag(signer.address()), blocks).await?;
    Ok(ExitCode::SUCCESS)
}
