//! The test ride. One `bex_simulate` per shard, sent alone, with the same request `run` would
//! send. Every shard ends as accepted, no-profit or failed - and in this recipe a no-profit is
//! the ordinary answer, because most splits sit unfunded and the machine's honest resting
//! state is refusal.
use crate::config::BotConfig;
use crate::head::Head;
use crate::request::{build_request, execute_selector};
use crate::sender::{self};
use crate::watchset::{shards, WatchSet};
use alloy::signers::local::PrivateKeySigner;
use anyhow::Result;
use reqwest::Client;
use serde_json::Value;
use url::Url;

pub const COMPUTE_REVERTED: &str = "Compute reverted";

/// One simulate per shard at the given head. Prints a row per shard as it comes back.
pub async fn simulate(
    cfg: &BotConfig,
    ws: &WatchSet,
    endpoint: &Url,
    signer: &PrivateKeySigner,
    head: &Head,
    override_code: bool,
) -> Result<()> {
    let client = Client::new();
    let solver_code = cfg
        .solver_code
        .as_ref()
        .map(|p| alloy::primitives::Bytes::from(crate::load_hex(p)));
    let executor_code = cfg
        .executor_code
        .as_ref()
        .map(|p| alloy::primitives::Bytes::from(crate::load_hex(p)));

    for (i, shard) in shards(&ws.splits, cfg.batch_size).iter().enumerate() {
        let mut req = build_request(
            cfg,
            ws,
            i,
            shard,
            head.number + 1,
            signer.address(),
            solver_code.clone(),
        );
        if override_code {
            let code = req.bex.compute.code.take();
            let mut o = serde_json::Map::new();
            if let Some(c) = code {
                o.insert(
                    format!("{:#x}", req.bex.compute.to),
                    serde_json::json!({"code": c}),
                );
            }
            if let Some(e) = &executor_code {
                o.insert(
                    format!("{:#x}", cfg.executor),
                    serde_json::json!({"code": e}),
                );
            }
            req.state_overrides = Some(Value::Object(o));
        }
        let body = sender::envelope("bex_simulate", &req);
        match sender::call(&client, signer, endpoint, body, sender::ENDPOINT_TIMEOUT).await {
            Ok(r) => print_row(i, shard.len(), &r),
            Err(e) => println!("shard {i}: transport error: {e}"),
        }
    }
    Ok(())
}

fn print_row(index: usize, size: usize, r: &Value) {
    let status = if r["accepted"].as_bool() == Some(true) {
        "accepted"
    } else {
        "rejected"
    };
    let issues = r["issues"]
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|i| i.as_str())
                .collect::<Vec<_>>()
                .join(",")
        })
        .unwrap_or_default();
    let compute_gas = r["compute"]["gasUsed"].as_u64().unwrap_or(0);
    let execute_gas = r["execute"]["gasUsed"]
        .as_u64()
        .map(|g| g.to_string())
        .unwrap_or_else(|| "-".into());
    let profit = r["execute"]["coinbaseProfitWei"]
        .as_str()
        .and_then(|s| s.parse::<u128>().ok())
        .map(|w| format!("{:.4} ETH to coinbase", w as f64 / 1e18))
        .unwrap_or_default();
    let revert = ["compute", "execute"]
        .iter()
        .find_map(|k| r[k]["revertData"].as_str())
        .filter(|s| s.len() > 4)
        .map(|rd| format!(" revert {}", explain_revert(rd)))
        .unwrap_or_default();
    println!("shard {index} ({size} splits): {status} [{issues}] compute {compute_gas} execute {execute_gas} {profit}{revert}");
}

/// The four selector of a revert, named when the recipe knows it.
pub fn explain_revert(revert_data: &str) -> String {
    let sel = &revert_data[..10.min(revert_data.len())];
    let name = match sel {
        "0xe39aafee" => "NoProfit()",
        "0xf896186e" => "ProfitBelowPlan()",
        "0x019af637" => "BadParams()",
        "0x2171b80b" => "BadPlan()",
        "0xecd588fb" => "InclusionBarUnpayable()",
        "0xd99123cb" => "TipFailed()",
        "0x4c64e4d6" => "RemainderFailed()",
        "0xdab1e993" => "UnexpectedCallback()",
        _ => "unknown",
    };
    format!("{revert_data} = {name}")
}

/// The execute selector, re-exported for tests.
#[allow(dead_code)]
pub fn selector() -> [u8; 4] {
    execute_selector()
}
