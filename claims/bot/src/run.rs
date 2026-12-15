//! The send loop. Every head: one request per shard, `bex_sendBundle`, signed. There is no
//! intelligence in this loop by design - the builder's compute lane evaluates the watch set on
//! the state of the block it is building, and a quiet market produces a NoProfit revert that
//! costs nobody anything. The bot's whole job is to be there every block, because the deposit
//! that makes a split worth claiming lands without warning.
use crate::config::BotConfig;
use crate::head::Head;
use crate::request::build_request;
use crate::sender;
use crate::watchset::{shards, WatchSet};
use alloy::signers::local::PrivateKeySigner;
use anyhow::Result;
use reqwest::Client;
use tracing::{info, warn};

pub async fn run(
    cfg: &BotConfig,
    ws: &WatchSet,
    signer: &std::sync::Arc<PrivateKeySigner>,
    mut heads: impl futures::Stream<Item = Head> + Unpin,
) -> Result<()> {
    let client = Client::new();
    let solver_code = cfg
        .solver_code
        .as_ref()
        .map(|p| alloy::primitives::Bytes::from(crate::load_hex(p)));
    let shards = shards(&ws.splits, cfg.batch_size);
    info!(
        shards = shards.len(),
        splits = ws.splits.len(),
        batch_size = cfg.batch_size,
        "claims lane live"
    );

    while let Some(head) = futures::StreamExt::next(&mut heads).await {
        tokio::time::sleep(std::time::Duration::from_millis(cfg.send_delay_ms)).await;
        for (i, shard) in shards.iter().enumerate() {
            let req = build_request(
                cfg,
                ws,
                i,
                shard,
                head.number + 1,
                signer.address(),
                solver_code.clone(),
            );
            let body = sender::envelope("bex_sendBundle", &req);
            let endpoint = cfg.endpoints[0].clone();
            let (client, signer) = (client.clone(), signer.clone());
            tokio::spawn(async move {
                match sender::send_bundle(
                    &client,
                    &signer,
                    &endpoint,
                    body,
                    sender::ENDPOINT_TIMEOUT,
                )
                .await
                {
                    Ok(hash) => info!(shard = i, target = head.number + 1, %hash, "sent"),
                    Err(e) => warn!(shard = i, "send failed: {e}"),
                }
            });
        }
    }
    Ok(())
}
