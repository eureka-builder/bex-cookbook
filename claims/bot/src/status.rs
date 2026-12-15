//! What landed. Scans recent blocks for `Claimed` events carrying the signer's tag on the
//! executor - the recipe's answer to "is it working", in the same shape as the rest of the
//! wire: chain first, everything else second.
use crate::abi::IClaimsExecutor;
use crate::config::BotConfig;
use crate::sender;
use alloy::primitives::B256;
use alloy::sol_types::SolEvent;
use anyhow::Result;
use reqwest::Client;
use serde_json::json;

/// Print every Claimed with `tag` in the last `blocks` blocks.
pub async fn status(cfg: &BotConfig, tag: B256, blocks: u64) -> Result<()> {
    let client = Client::new();
    let head_hex = sender::rpc(&client, &cfg.rpc_http, "eth_blockNumber", json!([])).await?;
    let head = u64::from_str_radix(
        head_hex.as_str().unwrap_or("0x0").trim_start_matches("0x"),
        16,
    )?;
    let from = head.saturating_sub(blocks);

    let topic0 = IClaimsExecutor::Claimed::SIGNATURE_HASH;
    let filter = json!({
        "address": format!("{:#x}", cfg.executor),
        "topics": [[format!("{topic0:#x}")], [format!("{tag:#x}")]],
        "fromBlock": format!("{from:#x}"),
        "toBlock": format!("{head:#x}"),
    });
    let logs = sender::rpc(&client, &cfg.rpc_http, "eth_getLogs", json!([filter])).await?;
    let arr = logs.as_array().cloned().unwrap_or_default();
    if arr.is_empty() {
        println!("no Claimed with your tag in the last {blocks} blocks");
        println!(
            "the honest resting state of this lane is silence: unfunded splits produce nothing"
        );
        return Ok(());
    }
    for log in arr {
        let data = log["data"].as_str().unwrap_or("0x");
        let split = log["topics"]
            .as_array()
            .and_then(|t| t.get(2))
            .and_then(|t| t.as_str())
            .unwrap_or("0x");
        let block = u64::from_str_radix(
            log["blockNumber"]
                .as_str()
                .unwrap_or("0x0")
                .trim_start_matches("0x"),
            16,
        )
        .unwrap_or(0);
        // bounty, paidToCoinbase - two words, non-indexed
        let w = |i: usize| -> u128 {
            let s = data.trim_start_matches("0x");
            u128::from_str_radix(&s[i * 64..(i + 1) * 64], 16).unwrap_or(0)
        };
        println!(
            "block {block}: split {split}, bounty {:.4} ETH, coinbase {:.4} ETH",
            w(0) as f64 / 1e18,
            w(1) as f64 / 1e18,
        );
    }
    Ok(())
}
