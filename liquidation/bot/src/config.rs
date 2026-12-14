//! `bot.toml` and what the bot reads from it. The shape mirrors the backrun recipe's config so
/// anyone who has run one BEX bot reads this one cold: endpoints, node, signer, solver code in
/// code mode, executor, and the economics of the floor. What is liquidation-specific is the
/// watch set path and the solver inputs an operator curates: the funding pool, the bonus and
/// conversion allowances, and the batch size the execute gas ceiling imposes.
use alloy::primitives::Address;
use anyhow::{Context, Result};
use serde::Deserialize;
use std::path::Path;
use url::Url;

#[derive(Clone, Debug, Deserialize)]
pub struct BotConfig {
    /// Builder BEX endpoints, first is primary.
    pub endpoints: Vec<Url>,
    /// Ethereum mainnet JSON-RPC URL.
    pub rpc_http: Url,
    /// WS URL for newHeads; absent: poll rpc_http.
    pub rpc_ws: Option<Url>,
    /// Solver runtime code file (hex), code mode. Absent: `solver` must be a deployed address.
    pub solver_code: Option<String>,
    /// Executor runtime code file (hex), for simulate's state-override evaluation before deploy.
    pub executor_code: Option<String>,
    /// The deployed solver address, when not in code mode.
    pub solver: Option<Address>,
    /// The executor the execute step targets. The recipe's executor is deployed once per pair
    /// configuration; until then simulate can evaluate through `executor_code` overrides.
    pub executor: Address,
    /// Env var holding the signer key.
    pub signer_key_env: String,
    /// Share of the profit that goes to block.coinbase, bps.
    pub builder_share_bps: u16,
    /// Who gets the profit after the builder's share. Default: the signer.
    pub payout_address: Option<Address>,
    /// The operator floor: below this profit no batch is worth a block slot, in wei.
    #[serde(with = "serde_display")]
    pub min_profit_wei: alloy::primitives::U256,
    /// The pending limit the builder admitted the signer with.
    pub pending_cap: Option<u64>,
    /// Positions per request. The execute gas ceiling (2M) and the tick-crossing cost of the
    /// funding swap make one the honest default; the evidence chapter of the README shows why.
    #[serde(default = "default_batch_size")]
    pub batch_size: usize,
    /// Milliseconds to wait after a head before sending, so the builder's block has content.
    #[serde(default = "default_send_delay")]
    pub send_delay_ms: u64,
}

fn default_batch_size() -> usize {
    1
}
fn default_send_delay() -> u64 {
    200
}

pub fn load_bot(path: &Path) -> Result<BotConfig> {
    let text = std::fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
    let cfg: BotConfig =
        toml::from_str(&text).with_context(|| format!("parse {}", path.display()))?;
    if cfg.endpoints.is_empty() {
        anyhow::bail!("bot.toml: endpoints is empty");
    }
    if cfg.batch_size == 0 {
        anyhow::bail!("bot.toml: batch_size must be at least 1");
    }
    Ok(cfg)
}

/// U256 in TOML as a decimal string or number, display-parsed.
mod serde_display {
    use alloy::primitives::U256;
    use serde::{Deserialize, Deserializer};

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<U256, D::Error> {
        let v = toml::Value::deserialize(d)?;
        let s = match v {
            toml::Value::String(s) => s,
            toml::Value::Integer(i) => i.to_string(),
            _ => {
                return Err(serde::de::Error::custom(
                    "min_profit_wei must be a decimal string",
                ))
            }
        };
        s.parse().map_err(serde::de::Error::custom)
    }
}
